// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import KernelLinked
import Maps
import Synchronization

// Page tables of shared spaces on all CPUs, at every boot (docs/lld/address-spaces.md,
// Tests). No program runs: a thread of the kernel loads a space's root and reads and writes
// as a program would. Each space has a lock in the place of its map.
//
// Every page of the two objects has its place in every space, and a pattern of its own, so a
// translation that is left when its frame has become another page reads wrong.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private var spaceCount: Int { 3 }
private var objectPages: Int { 8 }
private var placeCount: Int { 2 * objectPages }
private var roundCount: Int { 4 }
private var stepCount: Int { 150 }

/// The places begin a few pages before a table ends, so ranges go over into the next.
private var basePage: UInt64 { 0x1235_f8 }
/// A page in a table of its own, which maps the first or the second place's frame: entries
/// are replaced and removed there while the maps are only shared.
private var aliasPage: UInt64 { basePage + 1024 }

private func pattern(_ place: Int) -> UInt64 { 0x5350_4143_0000_0000 | UInt64(place) }
/// Where the pattern is in a page.
private func address(_ page: UInt64) -> UInt64 { page << 12 + 8 }

/// The word at `address`, or all ones when there is nothing to read there: in one step,
/// since another CPU may take the page away at any moment. No pattern is all ones.
private func fetch(_ address: UInt64) -> UInt64 {
    #if arch(x86_64)
    amd64_probe_fetch(address)
    #elseif arch(arm64)
    arm64_test_fetch(address)
    #else
    riscv_test_fixup(address)
    #endif
}

private var nothing: UInt64 { .max }

private func store(_ address: UInt64, _ value: UInt64) {
    // Sound: the test passes addresses that it has mapped to be written.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
}

/// Runs `body` on the space's root, as a program of it would read and write. With interrupts
/// masked: no other thread may run on the root.
private func onSpace<R>(_ root: UInt64, _ body: () -> R) -> R {
    withInterruptsMasked { masked in
        switchSpace(from: 0, to: root, &masked)
        let opened = openUserAccess()
        let result = body()
        closeUserAccess(opened)
        switchSpace(from: root, to: 0, &masked)
        return result
    }
}

private struct Shared: Counted, ~Copyable {
    let references = RefCount()
    let workers: Int
    let first: Use<MemoryObject>
    let second: Use<MemoryObject>
    let maps = InlineArray<3, SharedLock<Void>> { _ in SharedLock(()) }
    /// The references to the spaces of the round, as words.
    let spaces = InlineArray<3, Atomic<UInt64>> { _ in Atomic(0) }
    let tickets = Atomic<Int>(0)
    let waiting = Atomic<Int>(0)
    let generation = Atomic<Int>(0)
    let failures = Atomic<Int>(0)
    let entered = Atomic<Int>(0)
    let cleared = Atomic<Int>(0)
    let taken = Atomic<Int>(0)
    let seen = Atomic<Int>(0)
    let noMemory = Atomic<Int>(0)
    /// Every such allocation fails, once the workers are there.
    let refusing: UInt64

    init(_ workers: Int, _ first: consuming Use<MemoryObject>, _ second: consuming Use<MemoryObject>, refusing: UInt64) {
        self.workers = workers
        self.first = first
        self.second = second
        self.refusing = refusing
    }

    func check(_ passed: Bool, _ what: StaticString) {
        if passed { return }
        if failures.wrappingAdd(1, ordering: .relaxed).oldValue < 8 { log("    CPU \(cpuHint()): \(what)") }
    }

    /// Returns once all workers are here. It spins, with interrupts on.
    func meet() {
        let now = generation.load(ordering: .acquiring)
        if waiting.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue == workers {
            waiting.store(0, ordering: .relaxed)
            generation.wrappingAdd(1, ordering: .releasing)
            return
        }
        while generation.load(ordering: .acquiring) == now { processor_pause() }
    }

    func object(_ place: Int) -> Use<MemoryObject> { place < objectPages ? first.share() : second.share() }

    /// Another reference to the space `number` of the round.
    func space(_ number: Int) -> Ref<SpaceRoot> {
        // Acquiring: pairs with the store after the space was made.
        // Sound: a word that `leak` gave, whose reference stays in the box until the end of
        // the round, which is after every use of this.
        let owners = unsafe Ref<SpaceRoot>(adopting: UInt(spaces[number].load(ordering: .acquiring)))
        let new = owners.share()
        _ = owners.leak()
        return new
    }
}

/// What a fault does: finds or makes the page of `place`, and enters it at `page` of the
/// space, and reads it there while it has the map and the slot. False without memory.
private func fault(
    _ shared: borrowing Ref<Shared>, _ number: Int, _ place: Int, at page: UInt64, write: Bool,
    _ context: inout Sleepable
) -> Bool {
    let space = shared.object.space(number)
    let world = KernelWorld()
    while true {
        var wait: PageWait<KernelWorld>? = nil
        let isDone: Bool? = shared.object.maps[number].withShared(&context) { _, context in
            var walk = PageWalk(world, shared.object.object(place), page: UInt64(place % objectPages))
            do throws(Errno) {
                var look: PageLook
                repeat { look = try walk.look(&context) } while look == .claimed || look == .down
                switch look {
                case .resident: break
                case .zero:
                    let frame = try world.takeFrame()
                    world.zero(frame)
                    withBytes(ofFrame: frame) { bytes in
                        bytes.storeBytes(of: pattern(place), toByteOffset: 8, as: UInt64.self)
                    }
                    if !walk.put(frame, &context) {
                        world.freeFrame(frame)
                        shared.object.check(false, "a page could not be put into its object")
                        return false
                    }
                case .busy:
                    wait = walk.giveUpToWait()
                    return nil
                default:
                    shared.object.check(false, "a walk ended as it cannot")
                    return false
                }
                let protection: Protection = write ? Protection.read.union(.write) : .read
                let isAlias = page == aliasPage
                _ = try space.enter(page, frame: walk.frame!, protection, replacing: isAlias, &context)
                shared.object.entered.wrappingAdd(1, ordering: .relaxed)
                let found: UInt64 = onSpace(space.userRoot) {
                    let value = fetch(address(page))
                    // Not at the alias, so it stays.
                    if write && value != nothing { store(address(page), value) }
                    return value
                }
                // At the alias another may replace the entry, or remove it.
                let isRight = isAlias ? found == nothing || found == pattern(0) || found == pattern(1) : found == pattern(place)
                shared.object.check(isRight, "a page that was entered reads wrong")
                return true
            } catch {
                shared.object.check(error == .ENOMEM, "a fault failed with another error")
                shared.object.noMemory.wrappingAdd(1, ordering: .relaxed)
                return false
            }
        }
        if let isDone { return isDone }
        wait.take()!.wait(&context)
    }
}

/// The place whose pattern the page may show.
private func isRight(_ found: UInt64, at page: UInt64) -> Bool {
    if page == aliasPage { return found == pattern(0) || found == pattern(1) }
    return found == pattern(Int(page - basePage))
}

/// Reads pages of a space while others change its tables: with its root loaded and
/// interrupts on, so the CPU keeps what it has translated until it is told.
private func roam(_ shared: borrowing Ref<Shared>, _ number: Int, _ random: inout Random, _ context: inout Sleepable) {
    let space = shared.object.space(number)
    let root = space.userRoot
    var seed = random
    withPinned(&context) { _ in
        withInterruptsMasked { masked in switchSpace(from: 0, to: root, &masked) }
        let opened = openUserAccess()
        for _ in 0..<64 {
            let choice = seed.next(placeCount + 1)
            let page = choice == placeCount ? aliasPage : basePage + UInt64(choice)
            // Twice: the second read may use what the CPU kept of the first.
            for _ in 0..<2 {
                let found = fetch(address(page))
                if found == nothing { continue }
                shared.object.check(isRight(found, at: page), "a translation shows another page")
                shared.object.seen.wrappingAdd(1, ordering: .relaxed)
            }
        }
        closeUserAccess(opened)
        withInterruptsMasked { masked in switchSpace(from: root, to: 0, &masked) }
    }
    random = seed
}

private struct Random {
    var state: UInt64
    mutating func next(_ below: Int) -> Int {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Int(state % UInt64(below))
    }
}

private func steps(_ shared: borrowing Ref<Shared>, _ random: inout Random, _ context: inout Sleepable) {
    for _ in 0..<stepCount {
        let number = random.next(spaceCount)
        let place = random.next(placeCount)
        let from = random.next(placeCount)
        let span = PageSpan(first: basePage + UInt64(from), count: UInt64(1 + random.next(placeCount - from)))
        switch random.next(20) {
        case 0..<7:
            _ = fault(shared, number, place, at: basePage + UInt64(place), write: random.next(2) == 0, &context)
        case 7, 8:
            _ = fault(shared, number, random.next(2), at: aliasPage, write: false, &context)
        case 9:
            // What a fault does that finds, after it has entered, that the page is not the newest.
            let other = random.next(2)
            shared.object.maps[number].withShared(&context) { _, context in
                let space = shared.object.space(number)
                if case .page(let frame, _, _) = space.entry(aliasPage, &context) {
                    space.remove(aliasPage, frame: frame, &context)
                }
            }
            _ = fault(shared, number, other, at: aliasPage, write: false, &context)
        case 10, 11:
            shared.object.maps[number].withExclusive(&context) { _, context in
                let space = shared.object.space(number)
                space.clear(span, &context)
                if random.next(4) == 0 { space.clear(PageSpan(first: aliasPage, count: 1), &context) }
                onSpace(space.userRoot) {
                    for page in span.first..<span.end {
                        shared.object.check(readFaults(address(page)), "a cleared page can still be read")
                    }
                }
                shared.object.cleared.wrappingAdd(1, ordering: .relaxed)
            }
        case 12, 13:
            shared.object.maps[number].withExclusive(&context) { _, context in
                let space = shared.object.space(number)
                space.restrict(span, to: .read, &context)
                for page in span.first..<span.end {
                    if case .page(_, let protection, _) = space.entry(page, &context) {
                        shared.object.check(!protection.contains(.write), "a restricted page can be written")
                    }
                }
            }
        case 14, 15:
            // A truncation: the frame goes from every space that has it.
            let object = shared.object.object(place)
            let page = UInt64(place % objectPages)
            object.takeOut(page..<page + 1, &context)
            object.end(&context)
            shared.object.taken.wrappingAdd(1, ordering: .relaxed)
        default:
            roam(shared, number, &random, &context)
        }
    }
}

private enum Worker: ThreadBody {
    static func run(_ shared: consuming Ref<Shared>, _ context: inout Sleepable) {
        let me = shared.object.tickets.wrappingAdd(1, ordering: .relaxed).oldValue
        let workers = shared.object.workers
        var random = Random(state: UInt64(me + 1) &* 0x9e37_79b9_7f4a_7c15)
        shared.object.meet()
        if me == 0 && shared.object.refusing != 0 { failAllocations(shared.object.refusing, every: true) }
        for _ in 0..<roundCount {
            for number in 0..<spaceCount where number % workers == me {
                while true {
                    do throws(Errno) {
                        let space = try SpaceRoot.make()
                        // Releasing: pairs with the load in `space`.
                        shared.object.spaces[number].store(UInt64(space.leak()), ordering: .releasing)
                        break
                    } catch {
                        shared.object.check(error == .ENOMEM, "a space failed with another error")
                        shared.object.noMemory.wrappingAdd(1, ordering: .relaxed)
                    }
                }
            }
            shared.object.meet()
            steps(shared, &random, &context)
            shared.object.meet()
            // The spaces end, while pages that are in them are taken out.
            for number in 0..<spaceCount where number % workers == me {
                // Acquiring: as in `space`.
                // Sound: the word of the box's reference, which this takes over.
                let space = unsafe Ref<SpaceRoot>(adopting: UInt(shared.object.spaces[number].load(ordering: .acquiring)))
                space.end(&context)
            }
            if me >= spaceCount || workers <= spaceCount {
                for place in 0..<placeCount {
                    let object = shared.object.object(place)
                    let page = UInt64(place % objectPages)
                    object.takeOut(page..<page + 1, &context)
                    object.end(&context)
                }
            }
            shared.object.meet()
        }
    }
}

private func start(_ shared: borrowing Ref<Shared>, from index: Int, _ context: inout Sleepable) -> Bool {
    if index == shared.object.workers { return true }
    let cpu = usableCpu(index)
    do throws(Errno) {
        let thread = try spawn(Worker.self, shared.share(), ThreadName("space", cpu), priority: 120, on: .cpu(cpu),
                               &context)
        let rest = start(shared, from: index + 1, &context)
        thread.join(&context)
        return rest
    } catch {
        panic("no thread for the test of spaces: \(error)")
    }
}

private func makeShared(refusing: UInt64) throws(Errno) -> Ref<Shared> {
    let first = try MemoryObject.make(.anonymous, pages: UInt64(objectPages))
    let second = try MemoryObject.make(.anonymous, pages: UInt64(objectPages))
    guard let shared = Ref(Shared(min(usableCpus(), 8), first, second, refusing: refusing)) else { throw .ENOMEM }
    return shared
}

private func testShared(refusing: UInt64, _ context: inout Sleepable) -> Bool {
    let shared: Ref<Shared>
    do throws(Errno) { shared = try makeShared(refusing: refusing) } catch { return false }
    let made = start(shared, from: 0, &context)
    // Read one by one: `&&` would capture what is consumed below.
    let entered = shared.object.entered.load(ordering: .relaxed), seen = shared.object.seen.load(ordering: .relaxed)
    let cleared = shared.object.cleared.load(ordering: .relaxed), taken = shared.object.taken.load(ordering: .relaxed)
    let without = shared.object.noMemory.load(ordering: .relaxed)
    let failures = shared.object.failures.load(ordering: .relaxed)
    log("    \(entered) entries, \(cleared) ranges cleared, \(taken) pages taken out, \(seen) reads by others, \(without) without memory")
    _ = consume shared
    return made && failures == 0 && entered > 0 && seen > 0
}

// MARK: What a CPU has translated goes

/// One CPU reads a page, so that it keeps the translation, and another takes the page away,
/// while the first has the root loaded and interrupts on. Then the first looks again.
private struct Pair: Counted, ~Copyable {
    let references = RefCount()
    let space: Ref<SpaceRoot>
    let object: Use<MemoryObject>
    let step = Atomic<Int>(0)
    let failures = Atomic<Int>(0)

    init(_ space: consuming Ref<SpaceRoot>, _ object: consuming Use<MemoryObject>) {
        self.space = space
        self.object = object
    }

    func reach(_ step: Int) {
        // Releasing: pairs with the load in `await`.
        self.step.store(step, ordering: .releasing)
    }
    /// It spins, with interrupts as they are.
    func await(_ step: Int) {
        while self.step.load(ordering: .acquiring) != step { processor_pause() }
    }

    func check(_ passed: Bool, _ what: StaticString) {
        if passed { return }
        failures.wrappingAdd(1, ordering: .relaxed)
        log("    \(what)")
    }

    /// Makes the page, and enters it to be written.
    func enter(_ context: inout Sleepable) {
        do throws(Errno) {
            var frame: UInt32 = 0
            let world = KernelWorld()
            try world.withPage(object.ref, 0, isWrite: true, zeros: 0, &context) { found in frame = found }
            withBytes(ofFrame: frame) { bytes in bytes.storeBytes(of: pattern(0), toByteOffset: 8, as: UInt64.self) }
            _ = try space.enter(basePage, frame: frame, Protection.read.union(.write), &context)
        } catch {
            panic("no memory for the test of spaces: \(error.rawValue)")
        }
    }
}

private enum PairWorker: ThreadBody {
    static func run(_ pair: consuming Ref<Pair>, _ context: inout Sleepable) {
        // The test's trap handler, which `traps` needs, runs on the first CPU only.
        if Int(cpuHint()) == usableCpu(0) {
            look(pair, &context)
        } else {
            change(pair, &context)
        }
    }

    private static func look(_ pair: borrowing Ref<Pair>, _ context: inout Sleepable) {
        let root = pair.object.space.userRoot
        let at = address(basePage)
        withPinned(&context) { _ in
            withInterruptsMasked { masked in switchSpace(from: 0, to: root, &masked) }
            for way in 0..<3 {
                pair.object.await(4 * way + 1)
                let opened = openUserAccess()
                pair.object.check(fetch(at) == pattern(0), "an entered page reads wrong")
                store(at, pattern(0))
                closeUserAccess(opened)
                pair.object.reach(4 * way + 2)
                pair.object.await(4 * way + 3)
                withInterruptsMasked { _ in
                    let opened = openUserAccess()
                    switch way {
                    case 0: pair.object.check(readFaults(at), "a cleared page is still translated")
                    case 1:
                        pair.object.check(!readFaults(at) && traps(.write, at), "a restricted page is still written")
                    default: pair.object.check(readFaults(at), "a page that was taken out is still translated")
                    }
                    closeUserAccess(opened)
                }
                pair.object.reach(4 * way + 4)
            }
            withInterruptsMasked { masked in switchSpace(from: root, to: 0, &masked) }
        }
    }

    private static func change(_ pair: borrowing Ref<Pair>, _ context: inout Sleepable) {
        let page = PageSpan(first: basePage, count: 1)
        for way in 0..<3 {
            pair.object.await(4 * way)
            pair.object.enter(&context)
            pair.object.reach(4 * way + 1)
            pair.object.await(4 * way + 2)
            switch way {
            case 0: pair.object.space.clear(page, &context)
            case 1: pair.object.space.restrict(page, to: .read, &context)
            default: pair.object.object.takeOut(0..<1, &context)
            }
            pair.object.reach(4 * way + 3)
        }
        pair.object.await(12)
    }
}

private func testTranslations(_ context: inout Sleepable) -> Bool {
    if usableCpus() < 2 { return true }
    do throws(Errno) {
        let space = try SpaceRoot.make()
        let object = try MemoryObject.make(.anonymous, pages: 1)
        guard let pair = Ref(Pair(space, object)) else { return false }
        let one = try spawn(PairWorker.self, pair.share(), ThreadName("looks", usableCpu(0)), priority: 120,
                            on: .cpu(usableCpu(0)), &context)
        let other = try spawn(PairWorker.self, pair.share(), ThreadName("changes", usableCpu(1)), priority: 120,
                              on: .cpu(usableCpu(1)), &context)
        one.join(&context)
        other.join(&context)
        let failures = pair.object.failures.load(ordering: .relaxed)
        pair.object.space.end(&context)
        _ = consume pair
        return failures == 0
    } catch {
        panic("no memory for the test of spaces: \(error.rawValue)")
    }
}

// MARK: The count

/// Frames that callers have, and items of the zones, less what stacks and the kernel's page
/// tables hold.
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
@inline(never) func testAddressSpaces(_ context: inout Sleepable) {
    // What stays after a first pass is not counted against this test.
    var passed = testShared(refusing: 0, &context)
    passed = testTranslations(&context) && passed
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 10, &context)
    finishDropped(&context)
    let before = outstanding()
    report("translations are forgotten on other CPUs", testTranslations(&context) && isAllBack(before, &context))
    passed = testShared(refusing: 0, &context) && passed
    report("page tables of shared spaces", passed && isAllBack(before, &context))
    let survived = testShared(refusing: 11, &context)
    let refused = refusedAllocations()
    failAllocations(0)
    report("page tables with failing allocations", survived && refused > 0 && isAllBack(before, &context))
}
