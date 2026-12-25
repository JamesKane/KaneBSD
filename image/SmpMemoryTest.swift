// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Synchronization

// Memory on all CPUs at once, at every boot (docs/lld/kernel-memory.md, Tests): items that
// one CPU allocates and another frees, and mappings that are made and ended everywhere.
// A thread bound to each CPU does it.

private var workerLimit: Int { 16 }
private var itemRounds: Int { 2000 }
private var mapRounds: Int { 20 }

private struct Shared: Counted, ~Copyable {
    let references = RefCount()
    let workers: Int
    /// Items that wait for some CPU to free them: their addresses.
    let slots = InlineArray<64, Atomic<UInt64>> { _ in Atomic(0) }
    /// The address of each worker's mapping of the round, or 0.
    let mappings = InlineArray<16, Atomic<UInt64>> { _ in Atomic(0) }
    let tickets = Atomic<Int>(0)
    let waiting = Atomic<Int>(0)
    let generation = Atomic<Int>(0)
    let failures = Atomic<Int>(0)
    /// Items that another CPU had allocated, and mappings ended.
    let crossed = Atomic<Int>(0)
    let ended = Atomic<Int>(0)
    let frames = Atomic<UInt64>(0)
    let items = Atomic<UInt64>(0)

    init(_ workers: Int) { self.workers = workers }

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
}

private func word(_ address: UInt64) -> UnsafeMutablePointer<UInt64> {
    // Sound: only of memory that this test allocated and has not given back.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!
}

private func load(_ address: UInt64) -> UInt64 {
    // Sound: see `word`.
    unsafe word(address).pointee
}

private func store(_ address: UInt64, _ value: UInt64) {
    // Sound: see `word`.
    unsafe word(address).pointee = value
}

/// An item of the test's, with its size and who made it in it.
private func makeItem(_ size: Int, _ token: UInt64) -> UInt64 {
    // Sound: freed by `takeItem`, once.
    guard let memory = unsafe memory_allocate(size, 8) else { return 0 }
    let address = UInt64(UInt(bitPattern: memory))
    store(address, token)
    store(address + 8, UInt64(size))
    store(address + UInt64(size - 8), ~token)
    return address
}

private func takeItem(_ address: UInt64, _ shared: borrowing Ref<Shared>) {
    if address == 0 { return }
    let token = load(address), size = load(address + 8)
    shared.object.check(size >= 32 && size <= 4096 && load(address + size - 8) == ~token, "an item is damaged")
    if token >> 32 != UInt64(cpuHint()) { shared.object.crossed.wrappingAdd(1, ordering: .relaxed) }
    // Sound: from `memory_allocate` with this size, and the slot gave it to this thread alone.
    unsafe memory_free(word(address), Int(size), 8)
}

private func items(_ shared: borrowing Ref<Shared>, _ me: Int) {
    var random = UInt64(me + 1) &* 0x9e37_79b9_7f4a_7c15
    let sizes: InlineArray<4, Int> = [32, 192, 1024, 4096]
    for round in 0..<itemRounds {
        random ^= random << 13
        random ^= random >> 7
        random ^= random << 17
        let item = makeItem(sizes[Int(random >> 8 & 3)], UInt64(cpuHint()) << 32 | UInt64(round))
        // Releasing and acquiring: the one who takes it sees what was written.
        let old = shared.object.slots[Int(random >> 16 & 63)].exchange(item, ordering: .acquiringAndReleasing)
        takeItem(old, shared)
    }
    shared.object.meet()
    for index in 0..<64 { takeItem(shared.object.slots[index].exchange(0, ordering: .acquiringAndReleasing), shared) }
    shared.object.meet()
}

/// What a page of worker `of`'s mapping holds.
private func mark(_ of: Int, _ round: Int) -> UInt64 { 0x4d41_5000_0000_0000 | UInt64(of) << 32 | UInt64(round) }

/// Each maps, all read all mappings, each ends its own, and all find all of them gone.
private func mapTogether(_ shared: borrowing Ref<Shared>, _ me: Int, _ round: Int, _ context: inout Sleepable) {
    shared.object.meet()
    do throws(Errno) {
        let mapping = try Mapping.memory(pages: 1 + me % 3, &context)
        store(mapping.start.rawValue, mark(me, round))
        shared.object.mappings[me].store(mapping.start.rawValue, ordering: .releasing)
        seeAll(shared, round)
        // Nothing is made between the end and the looks, so no address is used again.
        shared.object.meet()
        mapping.end(&context)
        shared.object.ended.wrappingAdd(1, ordering: .relaxed)
    } catch {
        shared.object.check(error == .ENOMEM, "a mapping failed with another error")
        shared.object.mappings[me].store(0, ordering: .releasing)
        seeAll(shared, round)
        shared.object.meet()
    }
    shared.object.meet()
    for other in 0..<shared.object.workers {
        let address = shared.object.mappings[other].load(ordering: .acquiring)
        if address != 0 { shared.object.check(readFaults(address), "an ended mapping can still be read") }
    }
    shared.object.meet()
}

private func seeAll(_ shared: borrowing Ref<Shared>, _ round: Int) {
    shared.object.meet()
    for other in 0..<shared.object.workers {
        let address = shared.object.mappings[other].load(ordering: .acquiring)
        if address != 0 { shared.object.check(load(address) == mark(other, round), "another CPU's mapping reads wrong") }
    }
}

/// Makes and ends at once, with no steps in between.
private func churn(_ shared: borrowing Ref<Shared>, _ me: Int, _ context: inout Sleepable) {
    for round in 0..<50 {
        do throws(Errno) {
            let mapping = try Mapping.memory(pages: 1 + round % 4, &context)
            store(mapping.start.rawValue, mark(me, round))
            shared.object.check(load(mapping.start.rawValue) == mark(me, round), "a new mapping reads wrong")
            mapping.end(&context)
        } catch {
            shared.object.check(error == .ENOMEM, "a mapping failed with another error")
        }
    }
}

private func all(_ shared: borrowing Ref<Shared>, _ me: Int, _ context: inout Sleepable) {
    items(shared, me)
    for round in 0..<mapRounds { mapTogether(shared, me, round, &context) }
    churn(shared, me, &context)
}

/// Frames that neither the lists, the caches, the slabs, the cached stacks nor the page
/// tables have, and the items that callers have.
private func outstanding() -> (frames: UInt64, items: UInt64, isAgreed: Bool) {
    var items: UInt64 = 0
    var isAgreed = true
    forEachZone { name, counts, _ in
        if counts.used != counts.cached + counts.allocations - counts.frees { isAgreed = false }
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items, isAgreed)
}

/// Nobody allocates: all workers are at the step.
private func count(_ shared: borrowing Ref<Shared>, _ me: Int, isFirst: Bool) {
    shared.object.meet()
    if me == 0 {
        let now = outstanding()
        shared.object.check(now.isAgreed, "a zone's counters do not agree")
        if isFirst {
            shared.object.frames.store(now.frames, ordering: .relaxed)
            shared.object.items.store(now.items, ordering: .relaxed)
        } else {
            let frames = shared.object.frames.load(ordering: .relaxed)
            let items = shared.object.items.load(ordering: .relaxed)
            if now.frames != frames || now.items != items {
                log("    before: \(frames) frames, \(items) items; after: \(now.frames) and \(now.items)")
            }
            shared.object.check(now.frames == frames && now.items == items, "a frame or an item is lost")
        }
    }
    shared.object.meet()
}

private enum Worker: ThreadBody {
    static func run(_ shared: consuming Ref<Shared>, _ context: inout Sleepable) {
        let me = shared.object.tickets.wrappingAdd(1, ordering: .relaxed).oldValue
        // The first pass fills the caches, and makes the tables of the addresses.
        all(shared, me, &context)
        count(shared, me, isFirst: true)
        all(shared, me, &context)
        count(shared, me, isFirst: false)

        shared.object.meet()
        if me == 0 { failAllocations(7, every: true) }
        shared.object.meet()
        all(shared, me, &context)
        shared.object.meet()
        if me == 0 {
            shared.object.check(refusedAllocations() > 0, "nothing was refused")
            failAllocations(0)
        }
        count(shared, me, isFirst: false)
    }
}

private func start(_ shared: borrowing Ref<Shared>, from index: Int, _ context: inout Sleepable) -> Bool {
    if index == shared.object.workers { return true }
    let cpu = usableCpu(index)
    do throws(Errno) {
        let thread = try spawn(Worker.self, shared.share(), ThreadName("memory", cpu), priority: 120, on: .cpu(cpu),
                               &context)
        let rest = start(shared, from: index + 1, &context)
        thread.join(&context)
        return rest
    } catch {
        panic("no thread for the test of memory: \(error)")
    }
}

func testSmpMemory(_ context: inout Sleepable) {
    let workers = min(usableCpus(), workerLimit)
    guard let shared = Ref(Shared(workers)) else { panic("no memory") }
    let made = start(shared, from: 0, &context)
    let crossed = shared.object.crossed.load(ordering: .relaxed)
    log("    \(crossed) items freed on another CPU than made them, \(shared.object.ended.load(ordering: .relaxed)) mappings ended together")
    let passed = made && shared.object.failures.load(ordering: .relaxed) == 0 && (workers == 1 || crossed > 0)
    log("  test memory on \(workers) CPUs: \(passed ? "passed" : "FAILED")")
}
