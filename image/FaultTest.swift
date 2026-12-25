// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Maps
import Synchronization

// Faults, `fork` and what changes a map, together (docs/lld/address-spaces.md, Tests): threads
// of one space write, fork, unmap, protect and throw away the same pages, with random
// preemption and failing allocations. Each thread writes its own word of a page, so what it
// reads there says whether it was given the page as it is now, or one of another age.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private var privatePages: Int { 6 }
private var sharedPages: Int { 2 }
private var privateStart: UInt64 { 0x10_0000 }
private var sharedStart: UInt64 { 0x20_0000 }
private var workerLimit: Int { 4 }
private var stepCount: Int { 1500 }

/// The word of `worker` in a page.
private func word(_ start: UInt64, _ page: Int, _ worker: Int) -> UInt64 {
    start + UInt64(page) * 4096 + UInt64(worker) * 512
}

private func layout() -> MapLayout {
    MapLayout(first: 1, end: AddressSpace.endPage, text: 0x400, heapEnd: 0x600)
}

/// How often something happened to a page. Odd while it happens.
private struct Times: ~Copyable {
    private let count = Atomic<UInt64>(0)
    var now: UInt64 { count.load(ordering: .sequentiallyConsistent) }
    func turn() { count.wrappingAdd(1, ordering: .sequentiallyConsistent) }
    /// Nothing has happened since `before`, and nothing is happening.
    func isStill(_ before: UInt64) -> Bool { before & 1 == 0 && now == before }
}

private struct Page: ~Copyable {
    /// Unmapped and mapped anew.
    let remaps = Times()
    /// Made read-only and writable again.
    let protects = Times()
    /// `madvise(MADV_FREE)`.
    let frees = Times()
}

private struct Shared: Counted, ~Copyable {
    let references = RefCount()
    let workers: Int
    let space: Use<AddressSpace>
    let refusing: UInt64
    let pages = InlineArray<6, Page> { _ in Page() }
    /// One thread at a time changes the map.
    let changing = Atomic<Bool>(false)
    let tickets = Atomic<Int>(0)
    let finished = Atomic<Int>(0)
    let failures = Atomic<Int>(0)
    let forks = Atomic<Int>(0)
    let changes = Atomic<Int>(0)
    let reads = Atomic<Int>(0)

    init(_ workers: Int, _ space: consuming Use<AddressSpace>, refusing: UInt64) {
        self.workers = workers
        self.space = space
        self.refusing = refusing
    }

    func check(_ passed: Bool, _ what: StaticString) {
        if passed { return }
        // A broken kernel fails each step: a few lines say it.
        if failures.wrappingAdd(1, ordering: .relaxed).oldValue < 8 { log("    \(what)") }
    }
}

/// What a thread last wrote to its word of a private page, and what had happened to the page
/// by then. Without `isKnown`, something happened while it wrote.
private struct Wrote: BitwiseCopyable {
    var value: UInt64 = 0
    var remaps: UInt64 = 0
    var frees: UInt64 = 0
    var isKnown = true
}

private struct Worker: ~Copyable {
    let number: Int
    var last = InlineArray<6, Wrote>(repeating: Wrote())
    var lastShared = InlineArray<2, UInt64>(repeating: 0)
    var count: UInt64 = 0
    var random: UInt64

    init(_ number: Int) {
        self.number = number
        random = UInt64(number + 1) &* 0x9e37_79b9_7f4a_7c15
    }

    mutating func next(_ below: Int) -> Int {
        random ^= random << 13
        random ^= random >> 7
        random ^= random << 17
        return Int(random % UInt64(below))
    }

    /// A value that is this thread's alone, and newer than all before.
    mutating func value() -> UInt64 {
        count &+= 1
        return UInt64(number + 1) << 48 | count
    }

    /// Whether what was read is this thread's word, or nothing.
    func isMine(_ value: UInt64) -> Bool { value == 0 || value >> 48 == UInt64(number + 1) }
}

private func load(_ space: borrowing AddressSpace, _ address: UInt64,
                  _ context: inout Sleepable) -> UInt64? {
    do throws(Errno) {
        return try space.fetch(UInt64.self, UserInput(truncatingIfNeeded: UInt(address)), &context)
    } catch {
        return nil
    }
}

private func store(_ space: borrowing AddressSpace, _ address: UInt64, _ value: UInt64,
                   _ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        try space.store(value, to: UserOutput(truncatingIfNeeded: UInt(address)), &context)
        return true
    } catch {
        return false
    }
}

private func writePrivate(_ shared: borrowing Ref<Shared>, _ me: inout Worker, _ page: Int,
                          _ context: inout Sleepable) {
    let remaps = shared.object.pages[page].remaps.now, protects = shared.object.pages[page].protects.now
    let frees = shared.object.pages[page].frees.now
    let value = me.value()
    let at = word(privateStart, page, me.number)
    if store(shared.object.space.object, at, value, &context) {
        let isStill = shared.object.pages[page].remaps.isStill(remaps) && shared.object.pages[page].frees.isStill(frees)
        me.last[page] = Wrote(value: value, remaps: remaps, frees: frees, isKnown: isStill)
    } else {
        shared.object.check(
            !shared.object.pages[page].remaps.isStill(remaps) || !shared.object.pages[page].protects.isStill(protects),
            "a write is refused that the map allows")
    }
}

private func readPrivate(_ shared: borrowing Ref<Shared>, _ me: inout Worker, _ page: Int,
                         _ context: inout Sleepable) {
    let remaps = shared.object.pages[page].remaps.now, frees = shared.object.pages[page].frees.now
    guard let found = load(shared.object.space.object, word(privateStart, page, me.number), &context) else {
        shared.object.check(!shared.object.pages[page].remaps.isStill(remaps), "a read is refused that the map allows")
        return
    }
    shared.object.reads.wrappingAdd(1, ordering: .relaxed)
    shared.object.check(me.isMine(found), "a page shows what is not this thread's")
    let last = me.last[page]
    if !last.isKnown || !shared.object.pages[page].remaps.isStill(remaps) { return }
    if last.remaps != remaps {
        shared.object.check(found == 0, "a page that was mapped anew shows the old one")
    } else if last.frees != frees || !shared.object.pages[page].frees.isStill(frees) {
        shared.object.check(found == 0 || found == last.value, "a freed page is neither as it was nor zeros")
    } else {
        shared.object.check(found == last.value, "a page of another age is read")
    }
}

/// Unmaps a page and maps it anew, makes it read-only for a while, or says that it may be
/// thrown away.
private func change(_ shared: borrowing Ref<Shared>, _ me: inout Worker, _ context: inout Sleepable) {
    if shared.object.changing.exchange(true, ordering: .acquiring) { return }
    defer { shared.object.changing.store(false, ordering: .releasing) }
    let page = me.next(privatePages)
    let span = PageSpan(first: privateStart >> 12 + UInt64(page), count: 1)
    let all = Protection.read.union(.write)
    switch me.next(3) {
    case 0:
        shared.object.pages[page].remaps.turn()
        repeat {
            do throws(Errno) {
                try shared.object.space.object.unmap(span, &context)
                break
            } catch {
                shared.object.check(error == .ENOMEM, "unmap failed")
            }
        } while true
        repeat {
            do throws(Errno) {
                _ = try shared.object.space.object.map(MapRequest(.fixed(span.first), pages: 1, all), &context)
                break
            } catch {
                shared.object.check(error == .ENOMEM, "map failed")
            }
        } while true
        shared.object.pages[page].remaps.turn()
    case 1:
        shared.object.pages[page].protects.turn()
        for protection in [all.intersection(.read), all] as InlineArray<2, Protection> {
            repeat {
                do throws(Errno) {
                    try shared.object.space.object.protect(span, protection, &context)
                    break
                } catch {
                    shared.object.check(error == .ENOMEM, "mprotect failed")
                }
            } while true
            if protection == .read {
                // Nothing may write it now, through whatever translation a CPU had.
                let at = word(privateStart, page, me.number)
                shared.object.check(!store(shared.object.space.object, at, me.value(), &context),
                                    "a read-only page is written")
            }
        }
        shared.object.pages[page].protects.turn()
    default:
        shared.object.pages[page].frees.turn()
        do throws(Errno) {
            try shared.object.space.object.free(span, &context)
        } catch {
            shared.object.check(false, "madvise failed")
        }
        shared.object.pages[page].frees.turn()
    }
    shared.object.changes.wrappingAdd(1, ordering: .relaxed)
}

/// A child is what the parent was at the fork: it does not change, and what either writes
/// afterwards the other does not see, but for the memory that they share.
private func forkAndLook(_ shared: borrowing Ref<Shared>, _ me: inout Worker, _ context: inout Sleepable) {
    let page = me.next(privatePages), other = (me.number + 1) % shared.object.workers
    let remaps = shared.object.pages[page].remaps.now, frees = shared.object.pages[page].frees.now
    let child: Use<AddressSpace>
    do throws(Errno) {
        child = try shared.object.space.object.fork(&context)
    } catch {
        return shared.object.check(error == .ENOMEM, "fork failed")
    }
    let isStill = shared.object.pages[page].remaps.isStill(remaps) && shared.object.pages[page].frees.isStill(frees)
    // Sound: the child's use is held until this thread has left it.
    unsafe setOwnProgramRoot(child.object.userRoot, space: UInt64(child.objectAddress))
    let last = me.last[page]
    let mine = word(privateStart, page, me.number), theirs = word(privateStart, page, other)
    // A page that was being mapped anew at the fork may be missing in the child.
    if let found = load(child.object, mine, &context) {
        if isStill && last.isKnown && last.remaps == remaps && last.frees == frees {
            shared.object.check(found == last.value, "a child does not have what the parent wrote before")
        }
        let before = load(child.object, theirs, &context)
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 5000, &context)
        shared.object.check(load(child.object, theirs, &context) == before, "a child's memory changes under it")
        let value = me.value()
        if store(child.object, mine, value, &context) {
            shared.object.check(load(child.object, mine, &context) == value, "a child does not read what it wrote")
        }
        // What it wrote is not the parent's: the look below, after the switch back.
    } else {
        shared.object.check(!isStill, "a child lacks a page")
    }
    // The shared memory is one for both.
    let number = me.next(sharedPages)
    let at = word(sharedStart, number, me.number)
    shared.object.check(load(child.object, at, &context) == me.lastShared[number], "a child lacks what is shared")
    let value = me.value()
    shared.object.check(store(child.object, at, value, &context), "a child cannot write what is shared")
    me.lastShared[number] = value
    // Sound: the parent's use is the test's, which outlives its threads.
    unsafe setOwnProgramRoot(shared.object.space.object.userRoot, space: UInt64(shared.object.space.objectAddress))
    shared.object.check(load(shared.object.space.object, at, &context) == value,
                        "a parent lacks what a child wrote to what is shared")
    readPrivate(shared, &me, page, &context)
    child.end(&context)
    shared.object.forks.wrappingAdd(1, ordering: .relaxed)
}

private func steps(_ shared: borrowing Ref<Shared>, _ me: inout Worker, _ context: inout Sleepable) {
    for _ in 0..<stepCount {
        switch me.next(32) {
        case 0..<11: writePrivate(shared, &me, me.next(privatePages), &context)
        case 11..<23: readPrivate(shared, &me, me.next(privatePages), &context)
        case 23..<26:
            let page = me.next(sharedPages)
            let at = word(sharedStart, page, me.number)
            shared.object.check(load(shared.object.space.object, at, &context) == me.lastShared[page],
                                "a shared page is of another age")
            let value = me.value()
            shared.object.check(store(shared.object.space.object, at, value, &context), "a shared page is not written")
            me.lastShared[page] = value
        case 26..<29: change(shared, &me, &context)
        case 29: forkAndLook(shared, &me, &context)
        default: writePrivate(shared, &me, 0, &context)
        }
    }
}

private enum Writer: ThreadBody {
    static func run(_ shared: consuming Ref<Shared>, _ context: inout Sleepable) {
        var me = Worker(shared.object.tickets.wrappingAdd(1, ordering: .relaxed).oldValue)
        // All have been made before an allocation is made to fail.
        while shared.object.tickets.load(ordering: .relaxed) < shared.object.workers { processor_pause() }
        if me.number == 0 && shared.object.refusing != 0 { failAllocations(shared.object.refusing, every: true) }
        // Sound: the test's use outlives its threads.
        unsafe setOwnProgramRoot(shared.object.space.object.userRoot, space: UInt64(shared.object.space.objectAddress))
        steps(shared, &me, &context)
        // Sound: borrows nothing that could end before the mapping does.
        unsafe setOwnProgramRoot(0, space: 0)
        shared.object.finished.wrappingAdd(1, ordering: .relaxed)
    }
}

private func start(_ shared: borrowing Ref<Shared>, from index: Int, _ context: inout Sleepable) {
    if index == shared.object.workers { return }
    let cpu = usableCpu(index)
    do throws(Errno) {
        let thread = try spawn(Writer.self, shared.share(), ThreadName("fault", cpu), priority: 120, on: .cpu(cpu),
                               &context)
        start(shared, from: index + 1, &context)
        thread.join(&context)
    } catch {
        panic("no thread for the test of faults: \(error)")
    }
}

private func makeShared(refusing: UInt64, _ context: inout Sleepable) throws(Errno) -> Ref<Shared> {
    let space = try AddressSpace.make(layout())
    let all = Protection.read.union(.write)
    _ = try space.object.map(MapRequest(.fixed(privateStart >> 12), pages: UInt64(privatePages), all), &context)
    var request = MapRequest<KernelWorld>(.fixed(sharedStart >> 12), pages: UInt64(sharedPages), all)
    request.isShared = true
    _ = try space.object.map(request, &context)
    guard let shared = Ref(Shared(min(usableCpus(), workerLimit), space, refusing: refusing)) else { throw .ENOMEM }
    return shared
}

private func testShared(refusing: UInt64, _ context: inout Sleepable) -> Bool {
    let shared: Ref<Shared>
    do throws(Errno) { shared = try makeShared(refusing: refusing, &context) } catch { return false }
    start(shared, from: 0, &context)
    let reads = shared.object.reads.load(ordering: .relaxed), forks = shared.object.forks.load(ordering: .relaxed)
    let changes = shared.object.changes.load(ordering: .relaxed)
    let failures = shared.object.failures.load(ordering: .relaxed)
    let finished = shared.object.finished.load(ordering: .relaxed) == shared.object.workers
    log("    \(reads) reads, \(forks) forks, \(changes) changes, \(failures) wrong")
    _ = consume shared
    return finished && failures == 0 && reads > 0 && forks > 0 && changes > 0
}

// MARK: Pages held for I/O

/// A range across two pages is held, moved into and out of, and unmapped while it is held:
/// what is held stays, and what the program maps there afterwards is another page.
private func testHeld(_ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        let space = try AddressSpace.make(layout())
        let all = Protection.read.union(.write)
        _ = try space.object.map(MapRequest(.fixed(privateStart >> 12), pages: 2, all), &context)
        // Sound: the space's use is held until this thread has left it.
        unsafe setOwnProgramRoot(space.object.userRoot, space: UInt64(space.objectAddress))
        let at = privateStart + 4096 - 8
        var passed = true
        let range = try UserRange(UInt(at), count: 16)
        do {
            let held = space.object.hold(range, .write, &context)
            passed = held.count == 16 && held.pages == 2
            var bytes = InlineArray<16, UInt8> { UInt8(truncatingIfNeeded: $0 + 1) }
            var elements = bytes.mutableSpan
            var raw = elements.mutableBytes
            var data = held.mover()
            passed = data.take(raw.bytes) == 16 && data.remaining == 0 && passed
        }
        passed = load(space.object, at, &context) == 0x0807_0605_0403_0201 && passed
        passed = load(space.object, at + 8, &context) == 0x100f_0e0d_0c0b_0a09 && passed
        do {
            let held = space.object.hold(range, .read, &context)
            try space.object.unmap(PageSpan(first: privateStart >> 12, count: 2), &context)
            _ = try space.object.map(MapRequest(.fixed(privateStart >> 12), pages: 2, all), &context)
            passed = load(space.object, at, &context) == 0 && passed
            var bytes = InlineArray<16, UInt8>(repeating: 0)
            var elements = bytes.mutableSpan
            var raw = elements.mutableBytes
            var data = held.mover()
            passed = data.give(&raw) == 16 && passed
            for index in 0..<16 { passed = bytes[index] == UInt8(truncatingIfNeeded: index + 1) && passed }
        }
        // What cannot be held ends the range there.
        do {
            let held = space.object.hold(try UserRange(UInt(privateStart + 8192 - 8), count: 16), .read, &context)
            passed = held.count == 8 && held.pages == 1 && passed
        }
        // Sound: borrows nothing that could end before the mapping does.
        unsafe setOwnProgramRoot(0, space: 0)
        space.end(&context)
        return passed
    } catch {
        return false
    }
}

// MARK: The chains stay short

/// Forks `count` times, one after another with `overlap` 1, else with so many children alive
/// at once; the parent and some children write meanwhile. With no more pages than children,
/// no fault walks past what a child has left: only a new shadow's look at the whole chain
/// keeps it short (docs/lld/address-spaces.md, Copy-on-write). Returns the longest chain.
private func chainAfterForks(_ count: Int, pages chainPages: Int, overlap: Int, _ context: inout Sleepable) throws(Errno) -> Int {
    let space = try AddressSpace.make(layout())
    let all = Protection.read.union(.write)
    _ = try space.object.map(MapRequest(.fixed(privateStart >> 12), pages: UInt64(chainPages), all), &context)
    var first: Use<AddressSpace>? = nil, second: Use<AddressSpace>? = nil
    var third: Use<AddressSpace>? = nil, fourth: Use<AddressSpace>? = nil
    var longest = 0, isRight = true
    var written = InlineArray<8, UInt64>(repeating: 0)
    // Sound: the space's use is held until this thread has left it.
    unsafe setOwnProgramRoot(space.object.userRoot, space: UInt64(space.objectAddress))
    for round in 0..<count {
        let new = try space.object.fork(&context)
        let page = round % chainPages
        written[page] = UInt64(round + 1)
        if !store(space.object, word(privateStart, page, 0), written[page], &context) { isRight = false }
        if round % 3 == 0 {
            // Sound: as above, of the child.
            unsafe setOwnProgramRoot(new.object.userRoot, space: UInt64(new.objectAddress))
            if !store(new.object, word(privateStart, (round + 1) % chainPages, 1), 1, &context) { isRight = false }
            // Sound: as above.
            unsafe setOwnProgramRoot(space.object.userRoot, space: UInt64(space.objectAddress))
        }
        for page in 0..<chainPages {
            if load(space.object, word(privateStart, page, 0), &context) != written[page] { isRight = false }
            longest = max(longest, space.object.chainLength(at: privateStart, &context))
        }
        // The oldest ends, and the new one takes its place.
        var child: Use<AddressSpace>? = consume new
        switch round % overlap {
        case 0: swap(&child, &first)
        case 1: swap(&child, &second)
        case 2: swap(&child, &third)
        default: swap(&child, &fourth)
        }
        if let old = child.take() { old.end(&context) }
    }
    // Sound: borrows nothing that could end before the mapping does.
    unsafe setOwnProgramRoot(0, space: 0)
    if let last = first.take() { last.end(&context) }
    if let last = second.take() { last.end(&context) }
    if let last = third.take() { last.end(&context) }
    if let last = fourth.take() { last.end(&context) }
    space.end(&context)
    return isRight ? longest : Int.max
}

private func testChain(overlap: Int, _ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        let few = try chainAfterForks(10_000, pages: 4, overlap: overlap, &context)
        let many = try chainAfterForks(1_000, pages: 8, overlap: overlap, &context)
        log("    10000 forks, \(overlap) at once: the longest chain was \(few), and \(many) with 8 pages")
        return few >= 1 && few <= 8 && many >= 1 && many <= 8
    } catch {
        return false
    }
}

private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

/// Whether all that was taken is back. The ender and the reaper work in their own time.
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
/// `seed`: the random preemption that was set for the whole boot, which is put back.
@inline(never) func testFaults(seed: UInt64, _ context: inout Sleepable) {
    setPreemptSeed(seed == 0 ? 0x5eed : seed)
    // What stays after a first pass is not counted against this test.
    var passed = testShared(refusing: 0, &context)
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 10, &context)
    finishDropped(&context)
    let before = outstanding()
    passed = testShared(refusing: 0, &context) && passed
    report("faults, fork and changes of one space", passed && isAllBack(before, &context))
    let survived = testShared(refusing: 13, &context)
    let refused = refusedAllocations()
    failAllocations(0)
    report("faults and fork with failing allocations", survived && refused > 0 && isAllBack(before, &context))
    setPreemptSeed(seed)
    report("held pages of a program", testHeld(&context) && isAllBack(before, &context))
    report("chains stay short over 10000 forks", testChain(overlap: 1, &context) && isAllBack(before, &context))
    report("chains stay short over overlapping forks", testChain(overlap: 4, &context) && isAllBack(before, &context))
}
