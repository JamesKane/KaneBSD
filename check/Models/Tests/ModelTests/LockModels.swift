// SPDX-License-Identifier: BSD-2-Clause
// The models "Shared lock" and "Sleep lock" of docs/lld/threads.md, Tests: `SleepLockWord`,
// `SharedLockSteps` and lending, with `Exec.wait`, `makeReady` and the idle loop below them.
//
// Each thread is bound to a CPU of its own, which has an idle thread: where a woken thread
// goes is "Switch". No model has a timer. None is of every execution: each is of those
// within one or two preemptions, as said at each case (three CPUs that are not bounded are
// millions of states). A thread does not end: its CPU does nothing more when it returns. The priorities and lenders are checked at every
// release of the lending lock (CheckedExec.swift), and what a lock guards is a plain variable,
// so two that hold it at once, or that do not see each other's writes, are a race.
//
// The kernel's `SleepLock`, `SharedLock` and `KernelReaderCount` are written for the kernel
// only, so what they do around the steps is written again here. No model says anything about
// those, nor about the panics of a lock taken twice and of a chain that closes.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

/// What a model's thread does with a sleep lock.
private enum Take {
    case exec
    /// PLANTED, a copy of `SleepLockWord.take` with one step changed, and without the spins:
    /// the bit is set before the lending lock is taken.
    case bitEarly
}

/// What is not copyable, for closures to hold.
private final class Gate {
    let word: SleepLockWord<CheckedWorld>
    init(_ world: CheckedWorld, spins: Int) { word = SleepLockWord(world, spins: spins) }
}

private final class Shared {
    let steps: SharedLockSteps<Count>
    init(_ world: CheckedWorld) { steps = SharedLockSteps(world, spins: 0) }
}

private struct Locks {
    let rig: Rig
    let paths: Paths
    let words: [Gate]

    init(_ rig: Rig, _ paths: Paths, _ count: Int, spins: Int = 0) {
        (self.rig, self.paths) = (rig, paths)
        var words: [Gate] = []
        for index in 0..<count {
            words.append(Gate(rig.world, spins: spins))
            rig.world.names(sleepLock: index, Self.number(index))
        }
        self.words = words
    }

    static func number(_ index: Int) -> UInt64 { UInt64(1000 + index) }

    func take(_ index: Int, _ how: Take = .exec) {
        var context = Sleepable()
        let world = rig.world, gate = words[index]
        if how == .exec {
            let me = world.currentThread()
            let isHeld = gate.word.word.value != 0, blocked = world.timesBlocked(me)
            gate.word.take(world, Self.number(index), &context) { _, _, _ in }
            if isHeld && world.timesBlocked(me) == blocked { paths.took("found it held, and did not sleep") }
            return
        }
        let me = world.currentThread()
        if gate.word.word.compareExchange(0, me.rawValue, .acquiring) { return }
        // CHANGED: here, and not under the lending lock.
        let old = gate.word.word.or(SleepLockWord<CheckedWorld>.contested, .acquiring)
        if old == 0 {
            gate.word.word.store(me.rawValue, .relaxed)
            return
        }
        let owner = ThreadRef(old & ~SleepLockWord<CheckedWorld>.contested)
        if owner == .none { world.abandon("a lock is contested, and has no owner") }
        _ = world.withLock(world.lending.lock, &context, thenMasked: { _, masked in
            rig.exec.reschedule(.block, &masked)
        }) { spinning in
            if !rig.exec.lend(me, to: owner, for: Self.number(index), &spinning) {
                rig.model.expect(false, "a chain closes")
            }
            world[me].state.store(ThreadState.waiting.rawValue, .relaxed)
            world[me].wait.store(WaitState.waiting.rawValue, .relaxed)
            return true
        }
        world[me].wait.store(WaitState.none.rawValue, .relaxed)
    }

    func release(_ index: Int, _ how: Take = .exec) {
        var context = Sleepable()
        let world = rig.world, gate = words[index]
        if how == .exec { return gate.word.release(world, Self.number(index), &context) }
        // `release`, with a look before `handOff`, whose precondition would end the process.
        let me = world.currentThread()
        if gate.word.word.compareExchange(me.rawValue, 0, .releasing) { return }
        world.withLock(world.lending.lock, &context) { spinning in
            if !world.isAwaited(Self.number(index)) { world.abandon("a lock is contested, and nobody waits for it") }
            gate.word.handOff(world, Self.number(index), me, &spinning)
        }
    }
}

// MARK: Three threads and two locks

/// What the threads do, and what is so before they begin. Thread 0 is the worst and thread 2
/// the best.
private enum Story {
    /// 0 holds lock 0 and takes lock 1, which 1 takes; 2 takes lock 0. So 2 lends to 0, and,
    /// when 0 waits, on to 1.
    case chain
    /// 0 holds lock 0, and 1 and 2 take it: two wait for one lock.
    case twoWaiters
    /// 0 holds both locks, and each of the others takes one: two lenders for two locks.
    case twoLocks
}

private func sleepLocks(_ paths: Paths, _ story: Story, spins: Int = 0, how: Take = .exec) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let world = rig.world
        world.allAreBound = true
        // The locks that thread 0 holds from the start: its words name it.
        let owned = story == .twoLocks ? [0, 1] : [0]
        for index in owned { world.presets["sleep lock#\(index)"] = CheckedWorld.ref(0).rawValue }
        let locks = Locks(rig, paths, 2, spins: spins)
        let data = [model.plain("data 0") as Plain<UInt64>, model.plain("data 1")]
        func use(_ index: Int) { data[index].store(data[index].load() + 1) }

        let priorities: [UInt8] = [150, 120, 100]
        var threads: [ThreadRef] = []
        for number in 0..<3 {
            threads.append(rig.thread("t\(number)", priority: priorities[number], bound: number, runsOn: number) { [unowned rig] in
                let me = rig.world.currentThread()
                func lent() {
                    if rig.world.priority(me) < UInt64(priorities[number]) { paths.took("t\(number) was lent to") }
                    if rig.world.lenders(me) == 2 { paths.took("two lend to one") }
                }
                switch (story, number) {
                case (.chain, 0):
                    use(0)
                    locks.take(1, how)
                    lent()
                    use(1)
                    locks.release(1, how)
                    locks.release(0, how)
                case (.chain, 1):
                    locks.take(1, how)
                    use(1)
                    lent()
                    locks.release(1, how)
                case (.chain, 2), (.twoWaiters, 1), (.twoWaiters, 2), (.twoLocks, 2):
                    locks.take(0, how)
                    use(0)
                    lent()
                    locks.release(0, how)
                case (.twoWaiters, _):
                    use(0)
                    lent()
                    locks.release(0, how)
                case (.twoLocks, 0):
                    use(0)
                    use(1)
                    lent()
                    locks.release(1, how)
                    locks.release(0, how)
                default:
                    locks.take(1, how)
                    use(1)
                    locks.release(1, how)
                }
                rig.model.expect(rig.world.priority(me) == UInt64(priorities[number]), "what was lent is kept")
            })
        }
        for number in 0..<3 { _ = rig.idle(number) }
        for number in 0..<3 { rig.cpu(first: threads[number]) }
        rig.finish {
            for index in 0..<2 where locks.words[index].word.word.value != 0 { return "lock \(index) is left held" }
            return nil
        }
    }
}

// MARK: Two readers and a writer

/// `KernelReaderCount`, over the model's spin lock and wait list.
private struct Count: ReaderCount {
    typealias World = CheckedWorld
    let exec: Exec<CheckedWorld>
    let object: Object
    let look: Look

    enum Look {
        case locked
        /// PLANTED: the writer looks at the count without the spin lock, and sleeps for what
        /// it saw.
        case unlocked
        /// PLANTED: the writer looks under the spin lock, and joins the list under it again
        /// without looking.
        case apart
    }

    func change(_ context: inout Sleepable, _ body: (borrowing CheckedWorld.Plain) -> Bool) {
        object.withLock(&context) { guarded, spinning in
            if body(guarded.value) { guarded.waiters.wakeOne(exec.world, &spinning) }
        }
    }

    func sleep(_ context: inout Sleepable, until isDone: (borrowing CheckedWorld.Plain) -> Bool) {
        var seen: Bool? = switch look {
        case .locked: nil
        case .unlocked: isDone(object.guarded.value)
        case .apart: object.withLock(&context) { guarded, _ in isDone(guarded.value) }
        }
        do throws(Errno) {
            let _: Bool = try exec.wait(object, &context, reason: 0, deadline: nil) { guarded, _ in
                // CHANGED, when planted: the first time, what was seen before.
                let done = seen ?? isDone(guarded.value)
                seen = nil
                return done ? true : nil
            }
        } catch {
            exec.world.abandon("a wait without a deadline has timed out")
        }
    }
}

/// Readers on CPUs 0 and 1, a writer on CPU 2. `inside` begins with the first reader in.
private func sharedLock(_ paths: Paths, readerIsIn: Bool, look: Count.Look = .locked) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let world = rig.world
        world.allAreBound = true
        let object = Object(world, readerIsIn ? 1 : 0)
        let shared = Shared(world)
        world.names(sleepLock: 0, Locks.number(0))
        let count = Count(exec: rig.exec, object: object, look: look)
        let data: Plain<UInt64> = model.plain("data")
        let readers = model.ghost(readerIsIn ? 1 : 0), writing = model.ghost()

        func reader(_ number: Int, isIn: Bool) -> ThreadRef {
            rig.thread("reader \(number)", bound: number, runsOn: number) { [unowned rig] in
                var context = Sleepable()
                if !isIn {
                    shared.steps.enterShared(rig.world, count, Locks.number(0), &context) { _, _, _ in }
                    readers.store(readers.load() + 1)
                }
                model.expect(writing.load() == 0, "a reader and a writer are in")
                if readers.load() == 2 { paths.took("two readers at once") }
                let value = data.load()
                model.expect(value == 0 || value == 1, "not what a writer leaves")
                paths.took(value == 0 ? "read before the writer" : "read after the writer")
                readers.store(readers.load() - 1)
                shared.steps.leaveShared(count, &context)
            }
        }
        let first = reader(0, isIn: readerIsIn), second = reader(1, isIn: false)
        let writer = rig.thread("writer", bound: 2, runsOn: 2) { [unowned rig] in
            var context = Sleepable()
            shared.steps.enterExclusive(rig.world, count, Locks.number(0), &context) { _, _, _ in }
            model.expect(readers.load() == 0, "a writer and a reader are in")
            writing.store(1)
            data.store(1)
            writing.store(0)
            shared.steps.leaveExclusive(rig.world, Locks.number(0), &context)
        }
        for number in 0..<3 { _ = rig.idle(number) }
        for thread in [first, second, writer] { rig.cpu(first: thread) }
        rig.finish {
            if shared.steps.gate.word.value != 0 { return "the gate is left held" }
            if object.guarded.value.value != 0 { return "readers are left counted" }
            return object.guarded.waiters.isEmptyForEnd(rig, [writer])
        }
    }
}

@Suite struct SharedLockModels {
    @Test func holds() {
        let paths = Paths()
        verify("two readers and a writer", nil, preemptions: 1, sharedLock(paths, readerIsIn: false))
        verify("two readers and a writer, one reader in", nil, preemptions: 2, sharedLock(paths, readerIsIn: true))
        #expect(paths.taken.isSuperset(of: ["two readers at once", "read before the writer", "read after the writer"]),
                "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("count looked at without the spin lock", .race, shorten: 0, preemptions: 1,
               sharedLock(paths, readerIsIn: true, look: .unlocked))
        verify("count looked at in a section of its own", .deadlock, shorten: 0, preemptions: 1,
               sharedLock(paths, readerIsIn: true, look: .apart))
    }
}

@Suite struct SleepLockModels {
    @Test func holds() {
        let paths = Paths()
        verify("a chain of three", nil, preemptions: 2, sleepLocks(paths, .chain))
        verify("two wait for one lock", nil, preemptions: 1, sleepLocks(paths, .twoWaiters))
        verify("two lenders for two locks", nil, preemptions: 1, sleepLocks(paths, .twoLocks))
        verify("two wait for one lock, spinning first", nil, preemptions: 1, sleepLocks(paths, .twoWaiters, spins: 1))
        #expect(paths.taken.isSuperset(of: [
            "t0 was lent to", "t1 was lent to", "two lend to one", "found it held, and did not sleep",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("the bit set without the lending lock", .assertion, shorten: 0, preemptions: 1,
               sleepLocks(paths, .twoWaiters, how: .bitEarly))
        verify("two wait for one lock", .assertion, plant: "other waiters not moved", shorten: 0, preemptions: 1,
               sleepLocks(paths, .twoWaiters))
        verify("two lenders for two locks", .assertion, plant: "old owner not worked out again", shorten: 0,
               preemptions: 1, sleepLocks(paths, .twoLocks))
    }
}
