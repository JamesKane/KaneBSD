// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Synchronization

// Memory objects on all CPUs, at every boot (docs/lld/address-spaces.md, Tests): threads
// that read, claim, fill, take out and shadow the same few objects, with patterns in the
// pages, and a long chain that ends. There are no page tables yet, so a thread's "entry" is
// a use of an object, and its fault is a `PageWalk`.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private var pageCount: Int { 8 }
/// The first pages are the parent's own, and the rest are the file's.
private var parentPages: Int { 4 }
private var workerCount: Int { 6 }
private var roundCount: Int { 30 }
private var stepCount: Int { 40 }

private func filePattern(_ page: Int) -> UInt64 { 0x4649_4c45_0000_0000 | UInt64(page) }
private func parentPattern(_ page: Int) -> UInt64 { 0x5041_5245_0000_0000 | UInt64(page) }

/// In an entry: the page is the parent's or the file's.
private var inherited: UInt64 { 0 }
/// Nothing is promised of it.
private var unknown: UInt64 { .max }

private typealias Seen = InlineArray<8, UInt64>

/// An entry that one thread leaves for another, as a fork does: its use, as a word, or 0.
private struct Letter {
    var use: UInt = 0
    var seen = Seen(repeating: 0)
}

private struct Shared: Counted, ~Copyable {
    let references = RefCount()
    let file: Use<MemoryObject>
    /// A shadow of the file, which nobody writes once the threads run.
    let parent: Use<MemoryObject>
    let letters = SpinLock(InlineArray<4, Letter>(repeating: Letter()))
    let seeds = Atomic<UInt64>(1)
    let failures = Atomic<Int>(0)
    let accesses = Atomic<Int>(0)
    let taken = Atomic<Int>(0)
    let noMemory = Atomic<Int>(0)

    init(_ file: consuming Use<MemoryObject>, _ parent: consuming Use<MemoryObject>) {
        self.file = file
        self.parent = parent
    }

    func check(_ passed: Bool, _ what: StaticString) {
        if passed { return }
        if failures.wrappingAdd(1, ordering: .relaxed).oldValue < 8 { log("    \(what)") }
    }
}

private func load(_ frame: UInt32) -> UInt64 {
    withBytes(ofFrame: frame) { bytes in bytes.load(fromByteOffset: 4088, as: UInt64.self) }
}

private func store(_ frame: UInt32, _ value: UInt64) {
    withBytes(ofFrame: frame) { bytes in bytes.storeBytes(of: value, toByteOffset: 4088, as: UInt64.self) }
}

/// What a fault does, without its page tables. `value` is written, if there is one. Returns
/// what the page holds then, or nil when the access was refused.
private func access(
    _ use: borrowing Use<MemoryObject>, _ page: Int, write value: UInt64?, _ context: inout Sleepable
) throws(Errno) -> UInt64? {
    let world = KernelWorld()
    while true {
        var walk = PageWalk(world, use.share(), page: UInt64(page))
        var look: PageLook
        repeat { look = try walk.look(&context) } while look == .claimed || look == .down
        switch look {
        case .resident:
            guard let below = walk.frameBelow else {
                let frame = walk.frame!
                if let value { store(frame, value) }
                return load(frame)
            }
            if value == nil {
                if !walk.isStillEmptyAbove(&context) { continue }
                return load(below)
            }
            let own = try world.takeFrame()
            world.copy(below, to: own)
            store(own, value!)
            if !walk.put(own, &context) {
                world.freeFrame(own)
                return nil
            }
            return value
        case .zero, .file:
            let made = try world.takeFrame()
            world.zero(made)
            if look == .file { store(made, filePattern(page)) } else if let value { store(made, value) }
            if !walk.put(made, &context) {
                world.freeFrame(made)
                return nil
            }
            if look == .zero { return value ?? 0 }
            guard let value else { return filePattern(page) }
            // Made in the file's object: a shadow copies it from there.
            if walk.frameBelow == nil {
                store(made, value)
                return value
            }
            let own = try world.takeFrame()
            world.copy(made, to: own)
            store(own, value)
            if !walk.put(own, &context) {
                world.freeFrame(own)
                return nil
            }
            return value
        case .busy:
            let wait = walk.giveUpToWait()
            wait.wait(&context)
        case .refused: return nil
        case .claimed, .down: panic("a walk stops half way")
        }
    }
}

/// Reads a page of an entry and compares it with what the entry must see.
private func checkPage(
    _ shared: borrowing Ref<Shared>, _ use: borrowing Use<MemoryObject>, _ page: Int, _ expected: UInt64,
    _ context: inout Sleepable
) throws(Errno) {
    let found = try access(use, page, write: nil, &context)
    if expected == unknown { return }
    if expected != inherited {
        return shared.object.check(found == expected, "a page of an entry has changed")
    }
    if page < parentPages { return shared.object.check(found == parentPattern(page), "the parent's page is wrong") }
    // Refused while the file is short.
    shared.object.check(found == nil || found == filePattern(page), "the file's page is wrong")
}

private func shadow(
    _ use: borrowing Use<MemoryObject>, _ context: inout Sleepable
) throws(Errno) -> Use<MemoryObject> {
    try KernelWorld().makeShadow(of: use.share(), offset: 0, pages: UInt64(pageCount), &context)
}

/// One entry of a thread's own, for a while.
private struct Entry: ~Copyable {
    var use: Use<MemoryObject>
    var seen = Seen(repeating: 0)
    /// Another entry may see the object: a shadow before the first write.
    var needsCopy = false
}

private func write(
    _ shared: borrowing Ref<Shared>, _ entry: inout Entry, _ page: Int, _ value: UInt64, _ context: inout Sleepable
) throws(Errno) {
    if entry.needsCopy {
        entry.use = try shadow(entry.use, &context)
        entry.needsCopy = false
    }
    let found = try access(entry.use, page, write: value, &context)
    if let found {
        shared.object.check(found == value, "a write is not read back")
        entry.seen[page] = value
    } else {
        shared.object.check(page >= parentPages, "a write was refused")
    }
}

/// The other side of a fork: its own shadow, which shares all below with `entry`.
private func child(
    _ shared: borrowing Ref<Shared>, _ entry: inout Entry, _ page: Int, _ value: UInt64, _ context: inout Sleepable
) throws(Errno) {
    entry.needsCopy = true
    var other = Entry(use: entry.use.share(), seen: entry.seen, needsCopy: true)
    try write(shared, &other, page, value, &context)
    try checkPage(shared, other.use, (page + 1) % pageCount, other.seen[(page + 1) % pageCount], &context)
    // Half of them are left to the ender.
    if value & 1 == 0 { other.use.end(&context) } else { _ = consume other }
}

/// Leaves a copy of `entry` for whoever comes, and takes what somebody else left.
private func exchange(
    _ shared: borrowing Ref<Shared>, _ entry: inout Entry, _ box: Int, _ page: Int, _ value: UInt64,
    _ context: inout Sleepable
) throws(Errno) {
    entry.needsCopy = true
    let mine = Letter(use: entry.use.share().leak(), seen: entry.seen)
    let other = shared.object.letters.withLock(&context) { letters, _ in
        let other = letters[box]
        letters[box] = mine
        return other
    }
    if other.use == 0 { return }
    // Sound: a word that `leak` gave, which the box gave to this thread alone.
    var theirs = Entry(use: unsafe Use(adopting: other.use), seen: other.seen, needsCopy: true)
    shared.object.taken.wrappingAdd(1, ordering: .relaxed)
    try checkPage(shared, theirs.use, page, theirs.seen[page], &context)
    try write(shared, &theirs, (page + 3) % pageCount, value, &context)
    theirs.use.end(&context)
}

private func step(
    _ shared: borrowing Ref<Shared>, _ entry: inout Entry, _ random: UInt64, _ context: inout Sleepable
) throws(Errno) {
    let page = Int(random >> 8 & 7)
    let value = random | 1 << 63
    switch random % 16 {
    case 0..<4: try write(shared, &entry, page, value, &context)
    case 4..<7: try checkPage(shared, entry.use, page, entry.seen[page], &context)
    case 7, 8: try child(shared, &entry, page, value, &context)
    case 9: try exchange(shared, &entry, Int(random >> 16 & 3), page, value, &context)
    case 10: KernelWorld().collapse(entry.use.ref, &context)
    case 11:
        // As `MADV_FREE`: of an object that this entry alone has.
        if entry.needsCopy { return }
        entry.use.takeOut(UInt64(page)..<UInt64(page + 1), &context)
        entry.seen[page] = unknown
    case 12:
        // The file is cut, and grows again.
        shared.object.file.resize(to: UInt64(parentPages + Int(random >> 16 & 3)), &context)
        shared.object.file.resize(to: UInt64(pageCount), &context)
    case 13:
        shared.object.file.takeOut(UInt64(page)..<UInt64(pageCount), &context)
    case 14:
        // As `tmpfs` reads. Beyond the end is the caller's error, and others cut this
        // file, so only what is never cut.
        let found = try shared.object.file.withPage(UInt64(page % parentPages), .read, &context) { bytes in
            bytes.load(fromByteOffset: 4088, as: UInt64.self)
        }
        shared.object.check(found == 0 || found == filePattern(page % parentPages), "a page of the file is wrong")
    default:
        // As `execve` fills an object that only it has.
        let fresh = try MemoryObject.make(.anonymous, pages: 1 << 40)
        let at = random >> 24
        try fresh.withPage(at, .write, &context) { bytes in
            bytes.storeBytes(of: value, toByteOffset: 0, as: UInt64.self)
        }
        let found = try fresh.withPage(at, .read, &context) { bytes in bytes.load(fromByteOffset: 0, as: UInt64.self) }
        shared.object.check(found == value, "a page for the kernel is wrong")
        fresh.end(&context)
    }
}

private func round(_ shared: borrowing Ref<Shared>, _ random: inout UInt64, _ context: inout Sleepable) throws(Errno) {
    var entry = Entry(use: try shadow(shared.object.parent, &context))
    for _ in 0..<stepCount {
        random ^= random << 13
        random ^= random >> 7
        random ^= random << 17
        do throws(Errno) {
            try step(shared, &entry, random, &context)
            shared.object.accesses.wrappingAdd(1, ordering: .relaxed)
        } catch {
            shared.object.check(error == .ENOMEM, "a step failed with another error")
            shared.object.noMemory.wrappingAdd(1, ordering: .relaxed)
        }
    }
    for page in 0..<pageCount {
        do throws(Errno) { try checkPage(shared, entry.use, page, entry.seen[page], &context) } catch {
            shared.object.check(error == .ENOMEM, "a read failed with another error")
        }
    }
    entry.use.end(&context)
}

private enum Worker: ThreadBody {
    static func run(_ shared: consuming Ref<Shared>, _ context: inout Sleepable) {
        var random = shared.object.seeds.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
        for _ in 0..<roundCount {
            do throws(Errno) { try round(shared, &random, &context) } catch {
                shared.object.check(error == .ENOMEM, "a shadow failed with another error")
            }
        }
    }
}

private func spawnAndJoin(_ shared: borrowing Ref<Shared>, _ count: Int, _ context: inout Sleepable) {
    if count == 0 { return }
    while true {
        do throws(Errno) {
            let thread = try spawn(Worker.self, shared.share(), ThreadName("object", count), priority: 120, &context)
            spawnAndJoin(shared, count - 1, &context)
            return thread.join(&context)
        } catch {
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
        }
    }
}

/// The objects that the threads share, with their pages.
private func makeShared(_ context: inout Sleepable) throws(Errno) -> Ref<Shared> {
    let file = try MemoryObject.make(.file, pages: UInt64(pageCount))
    let parent = try KernelWorld().makeShadow(of: file.share(), offset: 0, pages: UInt64(pageCount), &context)
    for page in 0..<parentPages {
        // The file's pages of those numbers are holes, which `withPage` reads as zeros.
        _ = try access(parent, page, write: parentPattern(page), &context)
    }
    guard let shared = Ref(Shared(file, parent)) else { throw .ENOMEM }
    return shared
}

/// `refusing` starts the failing of every such allocation, once the objects are there. Made
/// with it on, they might never be: their number of allocations may be that very one.
private func testShared(refusing: UInt64, _ context: inout Sleepable) -> Bool {
    let shared: Ref<Shared>
    do throws(Errno) { shared = try makeShared(&context) } catch { return false }
    if refusing != 0 { failAllocations(refusing, every: true) }
    spawnAndJoin(shared, workerCount, &context)
    let left = shared.object.letters.withLock(&context) { letters, _ in
        let all = letters
        letters = InlineArray(repeating: Letter())
        return all
    }
    for index in 0..<4 where left[index].use != 0 {
        // Sound: a word that `leak` gave, taken out of its box.
        let use = unsafe Use<MemoryObject>(adopting: left[index].use)
        use.end(&context)
    }
    let passed = shared.object.failures.load(ordering: .relaxed) == 0
    let accesses = shared.object.accesses.load(ordering: .relaxed), taken = shared.object.taken.load(ordering: .relaxed)
    log("    \(accesses) steps on memory objects, \(taken) entries passed on, \(shared.object.noMemory.load(ordering: .relaxed)) without memory")
    _ = consume shared
    return passed && accesses > 0 && taken > 0
}

/// A chain of 10,000 objects, some with a page. It ends in a loop, on a stack of 16 KiB.
private func longChain(isDropped: Bool, _ context: inout Sleepable) throws(Errno) {
    var top = try MemoryObject.make(.anonymous, pages: 4)
    for link in 1..<10_000 {
        let new = try MemoryObject.make(.anonymous, pages: 4)
        if link % 100 == 0 {
            try new.withPage(UInt64(link / 100 % 4), .write, &context) { bytes in
                bytes.storeBytes(of: UInt64(link), toByteOffset: 0, as: UInt64.self)
            }
        }
        var backing: Use<MemoryObject>? = consume top
        new.object.withLock(&context) { state, _ in state.setBacking(backing.take()!, offset: 0) }
        top = consume new
    }
    if isDropped { _ = consume top } else { top.end(&context) }
}

private func testChain(_ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        try longChain(isDropped: false, &context)
        try longChain(isDropped: true, &context)
    } catch {
        return error == .ENOMEM
    }
    return true
}

/// Frames that callers have, and items of the zones, less what stacks and page tables hold.
private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

/// Whether all that was taken is back. The reaper ends the threads that were joined in its
/// own time.
private func isAllBack(_ before: (frames: UInt64, items: UInt64), _ context: inout Sleepable) -> Bool {
    var now = before
    for _ in 0..<200 {
        finishDropped(&context)
        now = outstanding()
        if now.frames == before.frames && now.items == before.items { return true }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
    }
    log("    before: \(before.frames) frames, \(before.items) items; after: \(now.frames) and \(now.items)")
    return false
}

// Not inlined: its objects would make the frame larger under which all other tests run.
@inline(never) func testMemoryObjects(_ context: inout Sleepable) {
    // The ender's and the reaper's first items are not counted against this test.
    var passed = testShared(refusing: 0, &context)
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 10, &context)
    finishDropped(&context)
    let before = outstanding()
    passed = testShared(refusing: 0, &context) && passed
    report("memory objects shared by threads", passed && isAllBack(before, &context))
    report("chains of 10,000 memory objects end", testChain(&context) && isAllBack(before, &context))
    let survived = testShared(refusing: 13, &context) && testChain(&context)
    let refused = refusedAllocations()
    failAllocations(0)
    report("memory objects with failing allocations", survived && refused > 0 && isAllBack(before, &context))
}
