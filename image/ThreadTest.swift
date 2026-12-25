// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import Synchronization

// Threads, waking, priorities and the slice, at every boot: once plainly, once with random
// preemption, and once with allocations that fail. On as many CPUs as schedule threads.
// What depends on the order of running is done by threads bound to CPU 0.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.frequency / 1000 * count }
private func counter() -> UInt64 { platform.value.now() }
private func pause(_ ticks: UInt64, _ context: inout Sleepable) { sleepThread(until: counter() + ticks, &context) }

private var memberLimit: Int { 16 }
private var itemsPerProducer: Int { 150 }

private struct Node: Waitable, ~Copyable {
    var hasToken = false
    let waiters = WaitList()
}

private struct Queue: Waitable, ~Copyable {
    var waiting = 0
    var made = 0
    var taken = 0
    var total = 0
    let waiters = WaitList()
}

private struct Gate: Waitable, ~Copyable {
    var isOpen = false
    let waiters = WaitList()
}

/// One of several who wait under one lock, each on a list of its own, as processes do under
/// the tree's.
private struct Mailboxes: ~Copyable {
    var letters = InlineArray<4, Int>(repeating: 0)
    var read = 0
}

/// What a wait returns that cannot be copied.
private struct Letter: ~Copyable {
    let number: Int
}

/// What the threads of one test share.
private struct Arena: Counted, ~Copyable {
    let references = RefCount()
    let nodes = InlineArray<16, SpinLock<Node>> { _ in SpinLock(Node()) }
    let queue = SpinLock(Queue())
    let gate = SpinLock(Gate())
    let mail = SpinLock(Mailboxes())
    let readers = InlineArray<4, GuardedWaitList<Mailboxes>> { _ in GuardedWaitList() }
    let writer = GuardedWaitList<Mailboxes>()
    let joined = Atomic<Int>(0)
    let members = Atomic<Int>(0)
    let passes = Atomic<Int>(0)
    let timeouts = Atomic<Int>(0)
    /// The priorities of the recorders, in the order in which they ran, a byte each.
    let order = Atomic<UInt64>(0)
    let lastSpinner = Atomic<Int>(0)
    let turns = Atomic<Int>(0)
    let spinUntil = Atomic<UInt64>(0)
    let isRight = Atomic<Bool>(true)
}

private func makeArena() -> Ref<Arena> {
    // Allocations may be made to fail.
    while true {
        if let arena = Ref(Arena()) { return arena }
    }
}

/// `spawn`, tried again while there is no memory.
private func start<B: ThreadBody>(
    _: B.Type, _ arena: borrowing Ref<Arena>, _ name: ThreadName, priority: UInt8, on binding: Binding,
    _ context: inout Sleepable
) -> ThreadHandle where B.Object == Arena {
    while true {
        do throws(Errno) {
            let handle = try spawn(B.self, arena.share(), name, priority: priority, on: binding, &context)
            spawned.wrappingAdd(1, ordering: .relaxed)
            return handle
        } catch {
            if error != .ENOMEM { panic("spawn: \(error)") }
            pause(milliseconds(1), &context)
        }
    }
}

/// Starts `count` threads, runs `body`, and joins them.
private func together<B: ThreadBody>(
    _ type: B.Type, _ arena: borrowing Ref<Arena>, _ count: Int, _ name: StaticString, priority: UInt8,
    on binding: Binding, _ context: inout Sleepable, then body: (inout Sleepable) -> Void
) where B.Object == Arena {
    if count == 0 { return body(&context) }
    let handle = start(type, arena, ThreadName(name, count), priority: priority, on: binding, &context)
    together(type, arena, count - 1, name, priority: priority, on: binding, &context, then: body)
    handle.join(&context)
}

private let spawned = Atomic<UInt64>(0)

/// Until the threads of the tests before these are given back too, and counts them in, so
/// that `settle` waits for these tests' own. What is left is the swapper, the reaper, the
/// ender, the vnode ender and the idle threads.
private func settleEarlier(_ context: inout Sleepable) {
    var others = 0
    repeat {
        others = 0
        forEachThread(&context) { thread in
            if thread.core.basePriority.load(.relaxed) != 255 { others += 1 }
        }
        if others > 4 { pause(milliseconds(1), &context) }
        // One that has left the list may still be in the reaper's hands.
    } while others > 4 || reapedThreads() < endedThreads()
    spawned.store(reapedThreads(), ordering: .relaxed)
}

/// Until the reaper has given back what the ended threads had.
private func settle(_ context: inout Sleepable) -> Bool {
    let deadline = counter() + milliseconds(10_000)
    // The reaper itself counts as spawned by `core`, and never ends.
    while reapedThreads() < spawned.load(ordering: .relaxed) {
        if counter() > deadline { return false }
        pause(milliseconds(1), &context)
    }
    return true
}

// MARK: A ring

private var rounds: Int { 100 }

private struct RingMember: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let count = arena.object.members.load(ordering: .relaxed)
        let mine = arena.object.joined.wrappingAdd(1, ordering: .relaxed).oldValue
        for _ in 0..<rounds {
            do throws(Errno) {
                let _: Bool = try arena.object.nodes[mine].wait(&context, reason: "ring", deadline: nil) { node, _ in
                    if !node.hasToken { return nil }
                    node.hasToken = false
                    return true
                }
            } catch {
                arena.object.isRight.store(false, ordering: .relaxed)
            }
            arena.object.passes.wrappingAdd(1, ordering: .relaxed)
            arena.object.nodes[(mine + 1) % count].withLock(&context) { node, spinning in
                node.hasToken = true
                node.waiters.wakeOne(&spinning)
            }
        }
    }
}

private func testRing(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    let count = min(max(4, 2 * KernelWorld().cpuCount), memberLimit)
    arena.object.members.store(count, ordering: .relaxed)
    together(RingMember.self, arena, count, "ring", priority: 120, on: .any, &context) { context in
        arena.object.nodes[0].withLock(&context) { node, spinning in
            node.hasToken = true
            node.waiters.wakeOne(&spinning)
        }
    }
    return arena.object.isRight.load(ordering: .relaxed) && arena.object.passes.load(ordering: .relaxed) == count * rounds
}

// MARK: Producers and consumers

private struct Producer: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        var random = UInt64(arena.object.joined.wrappingAdd(1, ordering: .relaxed).oldValue) &+ counter()
        for _ in 0..<itemsPerProducer {
            // Between a half and one and a half of the consumers' patience.
            random = random &* 6_364_136_223_846_793_005 &+ 1
            pause(milliseconds(1) / 2 + (random >> 33) % milliseconds(1), &context)
            arena.object.queue.withLock(&context) { queue, spinning in
                queue.waiting += 1
                queue.made += 1
                queue.waiters.wakeOne(&spinning)
            }
        }
    }
}

private struct Consumer: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        while true {
            do throws(Errno) {
                let goesOn: Bool = try arena.object.queue.wait(&context, reason: "item", deadline: counter() + milliseconds(1)) { queue, spinning in
                    if queue.waiting > 0 {
                        queue.waiting -= 1
                        queue.taken += 1
                        if queue.taken == queue.total { queue.waiters.wakeAll(&spinning) }
                        return true
                    }
                    return queue.taken == queue.total ? false : nil
                }
                if !goesOn { return }
            } catch {
                if error != .ETIMEDOUT { arena.object.isRight.store(false, ordering: .relaxed) }
                arena.object.timeouts.wrappingAdd(1, ordering: .relaxed)
            }
        }
    }
}

private func testQueue(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    let producers = 2, consumers = 4
    arena.object.queue.withLock(&context) { queue, _ in queue.total = producers * itemsPerProducer }
    together(Consumer.self, arena, consumers, "consumer", priority: 118, on: .any, &context) { context in
        together(Producer.self, arena, producers, "producer", priority: 120, on: .any, &context) { _ in }
    }
    let timeouts = arena.object.timeouts.load(ordering: .relaxed)
    let right = arena.object.queue.withLock(&context) { queue, _ in
        queue.taken == queue.total && queue.made == queue.total && queue.waiting == 0 && queue.waiters.isEmpty
    }
    log("    \(producers * itemsPerProducer) items, \(timeouts) waits timed out")
    return right && timeouts > 0 && arena.object.isRight.load(ordering: .relaxed)
}

// MARK: Making and joining many

private struct Counted1: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        arena.object.passes.wrappingAdd(1, ordering: .relaxed)
    }
}

private var batch: Int { 16 }
/// What a CPU keeps (core/mem/KernelSpace.swift).
private var stacksCached: Int { 8 }

private func makeAndJoin(_ threads: Int, _ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    var made = 0
    while made < threads {
        together(Counted1.self, arena, batch, "made", priority: 120, on: .any, &context) { _ in }
        made += batch
        // Or ended threads pile up while the reaper waits its turn.
        if !settle(&context) { return false }
    }
    return arena.object.passes.load(ordering: .relaxed) == made
}

/// What is allocated: frames, and items of the zones.
private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        let text = name.utf8CodeUnitCount
        if text != 9 { items &+= counts.allocations &- counts.frees }
    }
    // Which CPU keeps how many stacks is chance, so those are not counted. Nor are tables,
    // which stay, and are added when stacks spread over more addresses.
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

private func testMany(_ threads: Int, _ context: inout Sleepable) -> Bool {
    // The first round fills the cache of stacks, and makes the tables of their addresses.
    if !makeAndJoin(4 * batch, &context) { return false }
    let before = outstanding()
    let count = threadCount(&context)
    if !makeAndJoin(threads, &context) { return false }
    let after = outstanding()
    if before.frames != after.frames || before.items != after.items {
        log("    before: \(before.frames) frames, \(before.items) items; after: \(after.frames) and \(after.items)")
        return false
    }
    var walked = 0
    forEachThread(&context) { _ in walked += 1 }
    return threadCount(&context) == count && walked == count
}

// MARK: Priorities

private func currentPriority() -> UInt64 {
    let world = KernelWorld()
    return world[world.currentThread()].priority.load(.relaxed)
}

private func setPriority(_ thread: ThreadRef, _ priority: UInt64, _ context: inout Sleepable) {
    let world = KernelWorld()
    world.withLock(world.lending.lock, &context) { spinning in
        Exec(world).setPriority(thread, to: priority, &spinning)
    }
}

private struct Recorder: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let mine = currentPriority()
        var order = arena.object.order.load(ordering: .relaxed)
        while true {
            let (done, found) = arena.object.order.compareExchange(expected: order, desired: order << 8 | mine, ordering: .relaxed)
            if done { break }
            order = found
        }
    }
}

private func order(_ arena: borrowing Ref<Arena>) -> UInt64 { arena.object.order.load(ordering: .relaxed) }

private func check(_ arena: borrowing Ref<Arena>, _ name: StaticString, _ passed: Bool) {
    if passed { return }
    log("    priorities: \(name), order \(hex: order(arena))")
    arena.object.isRight.store(false, ordering: .relaxed)
}

private func record(_ arena: borrowing Ref<Arena>, _ priority: UInt8, _ context: inout Sleepable) -> ThreadHandle {
    start(Recorder.self, arena, "recorder", priority: priority, on: .cpu(0), &context)
}

/// Runs on CPU 0 at priority 120, and everything it makes does too.
private struct PriorityDriver: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let isPlain = KernelWorld().random() == nil
        // Worse ones wait, and then run in the order of their priorities.
        let low = record(arena, 160, &context), high = record(arena, 140, &context), middle = record(arena, 148, &context)
        check(arena, "a worse thread ran at once", !isPlain || order(arena) == 0)
        low.join(&context)
        high.join(&context)
        middle.join(&context)
        check(arena, "not in the order of priority", !isPlain || order(arena) == 140 << 16 | 148 << 8 | 160)

        // A better one runs at once.
        arena.object.order.store(0, ordering: .relaxed)
        let better = record(arena, 100, &context)
        check(arena, "a better thread waited", !isPlain || order(arena) == 100)
        better.join(&context)

        // A change while queued moves the thread.
        arena.object.order.store(0, ordering: .relaxed)
        let first = record(arena, 160, &context), raised = record(arena, 172, &context)
        setPriority(raised.thread, 130, &context)
        check(arena, "the word of the raised thread", !isPlain || KernelWorld()[raised.thread].priority.load(.relaxed) == 130)
        check(arena, "a raised thread that stays worse ran", !isPlain || order(arena) == 0)
        first.join(&context)
        raised.join(&context)
        check(arena, "a raised thread did not move", !isPlain || order(arena) == 130 << 8 | 160)

        // Raised above the one that runs, it runs at once.
        arena.object.order.store(0, ordering: .relaxed)
        let jumps = record(arena, 160, &context)
        setPriority(jumps.thread, 80, &context)
        check(arena, "a thread raised above waited", !isPlain || order(arena) == 80)
        jumps.join(&context)

        // Lowering one's own lets the better one in.
        arena.object.order.store(0, ordering: .relaxed)
        let waits = record(arena, 160, &context)
        let me = KernelWorld().currentThread()
        setPriority(me, 200, &context)
        check(arena, "the better one did not get in", !isPlain || order(arena) == 160)
        setPriority(me, 120, &context)
        waits.join(&context)
    }
}

private struct Spinner: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let mine = arena.object.joined.wrappingAdd(1, ordering: .relaxed).oldValue + 1
        while counter() < arena.object.spinUntil.load(ordering: .relaxed) {
            if arena.object.lastSpinner.exchange(mine, ordering: .relaxed) != mine {
                arena.object.turns.wrappingAdd(1, ordering: .relaxed)
            }
        }
    }
}

/// Two that never sleep share the CPU by slices, and one that wakes gets in between.
private struct SliceDriver: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let isPlain = KernelWorld().random() == nil
        arena.object.spinUntil.store(counter() + milliseconds(600), ordering: .relaxed)
        var late: UInt64 = 0
        together(Spinner.self, arena, 2, "spinner", priority: 130, on: .cpu(0), &context) { context in
            let deadline = counter() + milliseconds(150)
            sleepThread(until: deadline, &context)
            late = counter() - deadline
        }
        let turns = arena.object.turns.load(ordering: .relaxed)
        if isPlain {
            log("    \(turns) turns in 600 ms, woke \(late / (platform.value.frequency / 1_000_000)) us late")
            if turns < 3 || turns > 12 || late > milliseconds(50) { arena.object.isRight.store(false, ordering: .relaxed) }
        }
    }
}

private struct Sleeper: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        do throws(Errno) {
            let _: Bool = try arena.object.gate.wait(&context, reason: "gate", deadline: nil) { gate, _ in
                gate.isOpen ? true : nil
            }
        } catch {
            arena.object.isRight.store(false, ordering: .relaxed)
        }
        arena.object.passes.wrappingAdd(1, ordering: .relaxed)
    }
}

/// A better thread that is woken while this one is pinned runs only afterwards.
private struct PinDriver: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let sleeper = start(Sleeper.self, arena, "sleeper", priority: 80, on: .cpu(0), &context)
        // So that it sleeps, also when random preemption chose us.
        pause(milliseconds(2), &context)
        var ranWhilePinned = false
        withPinned(&context) { pinned in
            arena.object.gate.withLock(&pinned) { gate, spinning in
                gate.isOpen = true
                gate.waiters.wakeOne(&spinning)
            }
            let until = counter() + milliseconds(5)
            while counter() < until {}
            ranWhilePinned = arena.object.passes.load(ordering: .relaxed) != 0
        }
        let ranAfter = arena.object.passes.load(ordering: .relaxed) == 1
        if ranWhilePinned || (KernelWorld().random() == nil && !ranAfter) {
            log("    pinned: ran while pinned \(ranWhilePinned ? 1 : 0), after \(ranAfter ? 1 : 0)")
            arena.object.isRight.store(false, ordering: .relaxed)
        }
        sleeper.join(&context)
    }
}

private func drive<B: ThreadBody>(_: B.Type, _ context: inout Sleepable) -> Bool where B.Object == Arena {
    let arena = makeArena()
    let driver = start(B.self, arena, "driver", priority: 120, on: .cpu(0), &context)
    driver.join(&context)
    return arena.object.isRight.load(ordering: .relaxed)
}

// MARK: Waits that end by time, and threads that nobody waits for

private func testTimeout(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    let begin = counter()
    var timedOut = false
    do throws(Errno) {
        let _: Bool = try arena.object.gate.wait(&context, reason: "never", deadline: begin + milliseconds(20)) { _, _ in nil }
    } catch {
        timedOut = error == .ETIMEDOUT
    }
    let took = counter() - begin
    // A deadline that has passed does not sleep.
    var atOnce = false
    do throws(Errno) {
        let _: Bool = try arena.object.gate.wait(&context, reason: "past", deadline: begin) { _, _ in nil }
    } catch {
        atOnce = error == .ETIMEDOUT
    }
    let isEmpty = arena.object.gate.withLock(&context) { gate, _ in gate.waiters.isEmpty }
    return timedOut && atOnce && isEmpty && took >= milliseconds(20) && took < milliseconds(1000)
}

private var lettersEach: Int { 200 }

private struct Reader: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let mine = arena.object.joined.wrappingAdd(1, ordering: .relaxed).oldValue
        for number in 1...lettersEach {
            do throws(Errno) {
                let letter = try arena.object.mail.wait(on: arena.object.readers[mine], &context, reason: "letter", deadline: nil) {
                    mail, spinning -> Letter? in
                    if mail.letters[mine] == 0 { return nil }
                    let letter = Letter(number: mail.letters[mine])
                    mail.letters[mine] = 0
                    mail.read += 1
                    arena.object.writer.wakeAll(&mail, &spinning)
                    return letter
                }
                if letter.number != number { arena.object.isRight.store(false, ordering: .relaxed) }
            } catch {
                arena.object.isRight.store(false, ordering: .relaxed)
            }
        }
    }
}

/// Four threads, each woken through its own list only. A wake-up on a wrong list would leave
/// one asleep for ever.
private func testOutsideLists(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    together(Reader.self, arena, 4, "reader", priority: 120, on: .any, &context) { context in
        for number in 1...lettersEach {
            for reader in 0..<4 {
                do throws(Errno) {
                    try arena.object.mail.wait(on: arena.object.writer, &context, reason: "box", deadline: nil) {
                        mail, spinning -> Void? in
                        if mail.letters[reader] != 0 { return nil }
                        mail.letters[reader] = number
                        arena.object.readers[reader].wakeOne(&mail, &spinning)
                        return ()
                    }
                } catch {
                    arena.object.isRight.store(false, ordering: .relaxed)
                }
            }
        }
    }
    // One that times out leaves its list too.
    var timedOut = false
    do throws(Errno) {
        let deadline = counter() + milliseconds(5)
        let _: Bool = try arena.object.mail.wait(on: arena.object.writer, &context, reason: "never", deadline: deadline) { _, _ in nil }
    } catch {
        timedOut = error == .ETIMEDOUT
    }
    let isOver = arena.object.mail.withLock(&context) { mail, _ in
        var isEmpty = arena.object.writer.isEmpty(mail)
        for reader in 0..<4 { isEmpty = isEmpty && arena.object.readers[reader].isEmpty(mail) }
        return isEmpty && mail.read == 4 * lettersEach
    }
    return timedOut && isOver && arena.object.isRight.load(ordering: .relaxed)
}

private func testJoinAndDetach(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    let ended = start(Counted1.self, arena, "ended", priority: 120, on: .any, &context)
    pause(milliseconds(5), &context)
    ended.join(&context)
    do {
        _ = start(Counted1.self, arena, "detached", priority: 120, on: .any, &context)
    }
    return settle(&context) && arena.object.passes.load(ordering: .relaxed) == 2
}

/// Each allocation of `spawn` fails in turn: it throws, and nothing is left behind.
private func testRefusedSpawn(_ context: inout Sleepable) -> Bool {
    drive(RefusingDriver.self, &context)
}

private struct RefusingDriver: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        // `settle` is not to wait for this thread, which waits for it.
        spawned.wrappingSubtract(1, ordering: .relaxed)
        if !refuseSpawns(&context) { arena.object.isRight.store(false, ordering: .relaxed) }
        spawned.wrappingAdd(1, ordering: .relaxed)
    }
}

private func refuseSpawns(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    // More threads than the cache has stacks for, so that new ones are mapped. The caller
    // is bound, so that they all come from one CPU's cache.
    if !makeAndJoin(2 * batch, &context) { return false }
    let before = outstanding()
    var number: UInt64 = 0
    var refusals = 0
    var refused: UInt64 = 0
    // Sleepers hold every stack that is cached, so that `spawn` maps a new one.
    together(Sleeper.self, arena, stacksCached + 1, "holder", priority: 120, on: .any, &context) { context in
        repeat {
            number += 1
            failAllocations(number)
            do throws(Errno) {
                let handle = try spawn(Counted1.self, arena.share(), "refused", priority: 120, &context)
                spawned.wrappingAdd(1, ordering: .relaxed)
                refused = refusedAllocations()
                failAllocations(0)
                handle.join(&context)
            } catch {
                refused = refusedAllocations()
                failAllocations(0)
                if error != .ENOMEM { arena.object.isRight.store(false, ordering: .relaxed) }
                refusals += 1
            }
        } while refused != 0 && number < 100
        arena.object.gate.withLock(&context) { gate, spinning in
            gate.isOpen = true
            gate.waiters.wakeAll(&spinning)
        }
    }
    if !settle(&context) { return false }
    let after = outstanding()
    log("    spawn was refused \(refusals) times")
    return before.frames == after.frames && before.items == after.items && number < 100 && refusals >= 4
        && arena.object.isRight.load(ordering: .relaxed)
}

/// `allocateWaiting` sleeps before it tries again.
private func testWaitingAllocation(_ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        let zone = try Zone(name: "waiting", size: 64, alignment: 8)
        let begin = counter()
        failAllocations(1)
        // Sound: freed below, once.
        let item = unsafe allocateWaiting(zone, &context)
        let refused = refusedAllocations()
        failAllocations(0)
        let took = counter() - begin
        // Sound: from the zone, and not used again.
        unsafe zone.free(item)
        return refused == 1 && took >= milliseconds(10) && took < milliseconds(1000)
    } catch {
        return false
    }
}

// MARK: All of it

private func testRound(_ many: Int, _ context: inout Sleepable) {
    report("threads in a ring", testRing(&context))
    report("producers and consumers", testQueue(&context))
    report("a wait times out", testTimeout(&context))
    report("join and detach", testJoinAndDetach(&context))
    report("priorities", drive(PriorityDriver.self, &context))
    report("the slice", drive(SliceDriver.self, &context))
    report("pinned threads", drive(PinDriver.self, &context))
    report("many threads made and joined", testMany(many, &context))
}

func testThreads(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    log("  threads on \(usableCpus()) CPUs")
    settleEarlier(&context)
    let setting = loader.number(of: "debug.kane.preempt_seed") ?? 0
    setPreemptSeed(0)
    testRound(10_000, &context)

    let seed = setting != 0 ? setting : counter() | 1
    log("  with random preemption, seed \(seed)")
    setPreemptSeed(seed)
    testRound(1_000, &context)

    log("  with failing allocations")
    report("an allocation that waits", testWaitingAllocation(&context))
    report("a refused spawn", testRefusedSpawn(&context))
    failAllocations(7, every: true)
    report("threads in a ring", testRing(&context))
    report("producers and consumers", testQueue(&context))
    report("priorities", drive(PriorityDriver.self, &context))
    report("made and joined", makeAndJoin(500, &context))
    let refused = refusedAllocations()
    failAllocations(0)
    report("allocations were refused", refused > 0)
    setPreemptSeed(seed)
    report("lists outside of the value", testOutsideLists(&context))
    setPreemptSeed(setting)
}
