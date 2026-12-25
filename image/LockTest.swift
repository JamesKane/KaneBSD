// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Synchronization

// The locks that sleep, between threads. It needs four CPUs: CPU 0 is left to the thread
// that runs the tests, and the scenes of lending bind their threads to three others.
//
// What lending is tested by is who holds which priority, not who ran first, so the same holds
// with random preemption.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

/// Spins until `condition` holds, for at most five seconds.
private func soon(_ condition: () -> Bool) -> Bool {
    let start = platform.value.now()
    while !condition() {
        if platform.value.now() &- start > platform.value.frequency * 5 { return false }
        processor_pause()
    }
    return true
}

/// Long enough that others find a lock taken, and go to sleep.
private func dawdle() {
    for _ in 0..<500 { processor_pause() }
}

private func myself() -> ThreadRef { KernelWorld().currentThread() }
private func priority(_ thread: ThreadRef) -> UInt64 { KernelWorld()[thread].priority.load(.relaxed) }
private func myPriority() -> UInt64 { priority(myself()) }

private func join(_ thread: consuming ThreadHandle?, _ context: inout Sleepable) {
    switch consume thread {
    case .some(let thread): thread.join(&context)
    case .none: break
    }
}

/// Runs `count` threads of `B` on any CPU, and joins them all. False when one was not made.
private func together<B: ThreadBody>(
    _ body: B.Type, _ object: borrowing Ref<B.Object>, _ count: Int, _ name: StaticString, _ context: inout Sleepable
) -> Bool {
    if count == 0 { return true }
    while true {
        do throws(Errno) {
            let thread = try spawn(body, object.share(), ThreadName(name, count), priority: 120, &context)
            let rest = together(body, object, count - 1, name, &context)
            thread.join(&context)
            return rest
        } catch {
            // Allocations may be made to fail.
            if error != .ENOMEM { return false }
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
        }
    }
}

// Allocations may be made to fail.
private func makeFight() -> Ref<Fight> {
    while true {
        if let fight = Ref(Fight()) { return fight }
    }
}

private func makeScene() -> Ref<Scene> {
    while true {
        if let scene = Ref(Scene()) { return scene }
    }
}

private func makeLibrary() -> Ref<Library> {
    while true {
        if let library = Ref(Library()) { return library }
    }
}

// MARK: A lock that all fight for

private var fighters: Int { 8 }
private var rounds: Int { 2000 }

private struct Fight: ~Copyable, Counted {
    let references = RefCount()
    let total = SleepLock<UInt64>(0, reason: "fight")
}

private enum Fighter: ThreadBody {
    static func run(_ fight: consuming Ref<Fight>, _ context: inout Sleepable) {
        for _ in 0..<rounds {
            fight.object.total.withLock(&context) { total, _ in
                // Read and written apart, so that two inside at once would lose one.
                let before = total
                dawdle()
                total = before + 1
            }
        }
    }
}

private func testFight(_ context: inout Sleepable) -> Bool {
    let fight = makeFight()
    guard together(Fighter.self, fight, fighters, "fighter", &context) else { return false }
    return fight.object.total.withLock(&context) { total, _ in total == UInt64(fighters * rounds) }
}

// MARK: Lending

/// Low has priority 200, middle 150 and high 100.
private var low: UInt8 { 200 }
private var middle: UInt8 { 150 }
private var high: UInt8 { 100 }

private struct Scene: ~Copyable, Counted {
    let references = RefCount()
    let first = SleepLock<UInt8>(0, reason: "first")
    let second = SleepLock<UInt8>(0, reason: "second")
    /// The low thread.
    let lowThread = Atomic<UInt64>(0)
    let isHeld = Atomic<Bool>(false)
    let middleRuns = Atomic<Bool>(false)
    let isDone = Atomic<Bool>(false)
    let failures = Atomic<UInt32>(0)

    func check(_ isRight: Bool, _ what: StaticString) {
        if isRight { return }
        failures.wrappingAdd(1, ordering: .relaxed)
        log("    wrong: \(what)")
    }
}

private func start<B: ThreadBody>(
    _ body: B.Type, _ scene: borrowing Ref<Scene>, _ name: StaticString, _ priority: UInt8, _ helper: Int,
    _ context: inout Sleepable
) -> ThreadHandle? where B.Object == Scene {
    // The helpers' CPUs are the first, second and third after CPU 0 that are on.
    let cpu = usableCpu(helper)
    while true {
        do throws(Errno) {
            return try spawn(body, scene.share(), ThreadName(name), priority: priority, on: .cpu(cpu), &context)
        } catch {
            if error != .ENOMEM {
                scene.object.check(false, "a thread was not made")
                return nil
            }
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
        }
    }
}

/// The owner is running as it is lent to.
private enum RunningLow: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.first.withLock(&context) { _, _ in
            scene.object.isHeld.store(true, ordering: .releasing)
            scene.object.check(soon { myPriority() == UInt64(high) }, "the running owner is lent nothing")
        }
        scene.object.check(myPriority() == UInt64(low), "the running owner keeps what it was lent")
    }
}

private enum RunningHigh: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.check(soon { scene.object.isHeld.load(ordering: .acquiring) }, "the lock was not taken")
        scene.object.first.withLock(&context) { _, _ in
            scene.object.check(myPriority() == UInt64(high), "the new owner's priority")
        }
    }
}

/// The owner is in a run queue: a middle thread has its CPU.
private enum QueuedLow: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.lowThread.store(myself().rawValue, ordering: .releasing)
        let other: ThreadHandle? = scene.object.first.withLock(&context) { _, context in
            let other = start(QueuedMiddle.self, scene, "middle", middle, 1, &context)
            // Only lending lets this go on while the middle thread spins.
            scene.object.check(soon { myPriority() == UInt64(high) }, "the queued owner is lent nothing")
            return other
        }
        scene.object.check(myPriority() == UInt64(low), "the queued owner keeps what it was lent")
        join(other, &context)
    }
}

private enum QueuedMiddle: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.middleRuns.store(true, ordering: .releasing)
        scene.object.check(soon { scene.object.isDone.load(ordering: .acquiring) }, "the high thread did not get the lock")
    }
}

private enum QueuedHigh: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.check(soon {
            // The low thread stays while it holds the lock, which it does until this takes it.
            scene.object.middleRuns.load(ordering: .acquiring)
                && KernelWorld()[ThreadRef(scene.object.lowThread.load(ordering: .acquiring))].state.load(.relaxed)
                    == ThreadState.ready.rawValue
        }, "the low thread was not queued")
        scene.object.first.withLock(&context) { _, _ in
            scene.object.check(myPriority() == UInt64(high), "the new owner's priority")
        }
        scene.object.isDone.store(true, ordering: .releasing)
    }
}

/// The owner of the first lock waits for the second, whose owner is lent to in turn.
private enum Holder: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.second.withLock(&context) { _, _ in
            scene.object.isHeld.store(true, ordering: .releasing)
            scene.object.check(soon { myPriority() == UInt64(high) }, "the end of the chain is lent nothing")
            // It waits for this lock, so it is there.
            let waiter = ThreadRef(scene.object.lowThread.load(ordering: .acquiring))
            scene.object.check(priority(waiter) == UInt64(high), "the waiting owner is lent nothing")
            scene.object.check(KernelWorld()[waiter].wait.load(.relaxed) == WaitState.waiting.rawValue,
                               "the low thread does not wait")
        }
        scene.object.check(myPriority() == UInt64(low), "the end of the chain keeps what it was lent")
    }
}

private enum WaitingLow: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.check(soon { scene.object.isHeld.load(ordering: .acquiring) }, "the lock was not taken")
        scene.object.first.withLock(&context) { _, context in
            scene.object.lowThread.store(myself().rawValue, ordering: .releasing)
            scene.object.second.withLock(&context) { _, _ in
                scene.object.check(myPriority() == UInt64(high), "the woken owner's priority")
            }
            scene.object.check(myPriority() == UInt64(high), "the release of one lock took what another lends")
        }
        scene.object.check(myPriority() == UInt64(low), "the waiting owner keeps what it was lent")
    }
}

private enum WaitingHigh: ThreadBody {
    static func run(_ scene: consuming Ref<Scene>, _ context: inout Sleepable) {
        scene.object.check(soon {
            let waiter = ThreadRef(scene.object.lowThread.load(ordering: .acquiring))
            return waiter != .none && KernelWorld()[waiter].wait.load(.relaxed) == WaitState.waiting.rawValue
        }, "the low thread does not wait")
        scene.object.first.withLock(&context) { _, _ in
            scene.object.check(myPriority() == UInt64(high), "the new owner's priority")
        }
    }
}

private func testRunning(_ context: inout Sleepable) -> Bool {
    let scene = makeScene()
    let first = start(RunningLow.self, scene, "low", low, 1, &context)
    let second = start(RunningHigh.self, scene, "high", high, 2, &context)
    join(first, &context)
    join(second, &context)
    return scene.object.failures.load(ordering: .relaxed) == 0
}

private func testQueued(_ context: inout Sleepable) -> Bool {
    let scene = makeScene()
    let first = start(QueuedLow.self, scene, "low", low, 1, &context)
    let second = start(QueuedHigh.self, scene, "high", high, 2, &context)
    join(first, &context)
    join(second, &context)
    return scene.object.failures.load(ordering: .relaxed) == 0
}

private func testWaiting(_ context: inout Sleepable) -> Bool {
    let scene = makeScene()
    let first = start(Holder.self, scene, "holder", low, 1, &context)
    let second = start(WaitingLow.self, scene, "low", low, 2, &context)
    let third = start(WaitingHigh.self, scene, "high", high, 3, &context)
    join(first, &context)
    join(second, &context)
    join(third, &context)
    return scene.object.failures.load(ordering: .relaxed) == 0
}

// MARK: Readers and writers

/// Of every three threads one writes.
private var users: Int { 6 }

private struct Pair {
    var first: UInt64 = 0
    var second: UInt64 = 0
}

private struct Library: ~Copyable, Counted {
    let references = RefCount()
    let pair = SharedLock(Pair(), reason: "pair", order: .vnode)
    let met = Atomic<UInt32>(0)
    let tickets = Atomic<Int>(0)
    let readers = Atomic<Int>(0)
    let writers = Atomic<Int>(0)
    let failures = Atomic<UInt32>(0)

    func check(_ isRight: Bool) {
        if !isRight { failures.wrappingAdd(1, ordering: .relaxed) }
    }
}

/// Two of them are inside at once, or neither gets further.
private enum Meeter: ThreadBody {
    static func run(_ library: consuming Ref<Library>, _ context: inout Sleepable) {
        library.object.pair.withShared(&context) { _, _ in
            library.object.met.wrappingAdd(1, ordering: .relaxed)
            library.object.check(soon { library.object.met.load(ordering: .relaxed) >= 2 })
        }
    }
}

private enum User: ThreadBody {
    /// Every second time without waiting first, and with waiting only if that fails.
    static func run(_ library: consuming Ref<Library>, _ context: inout Sleepable) {
        let writes = library.object.tickets.wrappingAdd(1, ordering: .relaxed).oldValue % 3 == 0
        for round in 0..<500 {
            let tries = round % 2 == 1
            if writes {
                if tries, library.object.pair.tryExclusive(&context, { pair, _ in write(library.object, &pair) }) != nil { continue }
                library.object.pair.withExclusive(&context) { pair, _ in write(library.object, &pair) }
            } else {
                if tries, library.object.pair.tryShared(&context, { pair, _ in read(library.object, pair) }) != nil { continue }
                library.object.pair.withShared(&context) { pair, _ in read(library.object, pair) }
            }
        }
    }

    private static func write(_ library: borrowing Library, _ pair: inout Pair) {
        let others = library.writers.wrappingAdd(1, ordering: .relaxed).oldValue
        library.check(others == 0 && library.readers.load(ordering: .relaxed) == 0)
        pair.first += 1
        dawdle()
        pair.second += 1
        library.writers.wrappingSubtract(1, ordering: .relaxed)
    }

    private static func read(_ library: borrowing Library, _ pair: Pair) {
        library.readers.wrappingAdd(1, ordering: .relaxed)
        library.check(library.writers.load(ordering: .relaxed) == 0)
        let first = pair.first
        dawdle()
        library.check(first == pair.second)
        library.readers.wrappingSubtract(1, ordering: .relaxed)
    }
}

private func testShared(_ context: inout Sleepable) -> Bool {
    let library = makeLibrary()
    guard together(Meeter.self, library, 2, "meeter", &context),
          together(User.self, library, users, "user", &context) else { return false }
    let written = UInt64(users / 3 * 500)
    let isWhole = library.object.pair.withShared(&context) { pair, _ in pair.first == written && pair.second == written }
    return isWhole && heldLocks().count == 0 && library.object.failures.load(ordering: .relaxed) == 0
}

// MARK: All of it

private func testRound(_ context: inout Sleepable) {
    report("a lock that all fight for", testFight(&context))
    if usableCpus() < 4 {
        log("  lending is not tested: it needs 4 CPUs")
        report("readers and writers", testShared(&context))
        return
    }
    report("lending to a running thread", testRunning(&context))
    report("lending to a queued thread", testQueued(&context))
    report("lending along a chain to a waiting thread", testWaiting(&context))
    report("readers and writers", testShared(&context))
}

func testLocks(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    testRound(&context)
    let setting = loader.number(of: "debug.kane.preempt_seed") ?? 0
    let seed = setting != 0 ? setting : platform.value.now() | 1
    log("  locks with random preemption, seed \(seed)")
    setPreemptSeed(seed)
    testRound(&context)
    log("  locks with failing allocations")
    failAllocations(7, every: true)
    testRound(&context)
    failAllocations(0)
    setPreemptSeed(setting)
}
