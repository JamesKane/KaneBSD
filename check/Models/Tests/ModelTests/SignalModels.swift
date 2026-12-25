// SPDX-License-Identifier: BSD-2-Clause
//
// The steps of services/process/SignalSteps.swift, which are the kernel's: "The SIGCHLD
// record, with a parent that exits" of docs/lld/process-lifecycle.md, and "A signal to a
// process with two threads, one of which ends or blocks it" of docs/lld/syscall-path.md, with
// a thread that parks. What the locks guard is words of the model. The queue itself,
// PendingSignals.swift, is not run here, and no thread sleeps: a woken one is a word that it
// waits for, and the waking itself is the model "Attention".
import Check
import CheckedWorld
import Core
import KernelFoundation
import Processes
import Signals
import Testing

/// Sent to the process whose threads are the model's.
private let user = Signal.user1

/// The words of one process, under its lock.
private final class Words {
    let lock: CheckedWorld.Lock
    /// The signals that are pending for it as a whole, and the children whose record is on
    /// its queue, a bit for each.
    let pending, records: Plain<UInt64>
    let stopped, exiting: Plain<UInt64>
    /// By thread.
    let mask, ending, parked: [Plain<UInt64>]
    /// By thread, what `attention` is in the kernel: set by whoever holds the lock, cleared
    /// by the thread without it.
    let attention: [Check.Atomic<UInt64>]

    /// `parkedFrom`: the threads from this one on are parked when the model begins.
    init(_ model: Model, _ world: CheckedWorld, _ name: String, threads: Int, parkedFrom: Int = .max) {
        lock = world.makeLock("process", .object)
        pending = model.plain("\(name) pending")
        records = model.plain("\(name) records")
        stopped = model.plain("\(name) stopped")
        exiting = model.plain("\(name) exiting")
        mask = (0..<threads).map { model.plain("\(name) mask \($0)") }
        ending = (0..<threads).map { model.plain("\(name) ending \($0)") }
        parked = (0..<threads).map { model.plain("\(name) parked \($0)", $0 >= parkedFrom ? 1 : 0) }
        attention = (0..<threads).map { model.atomic("\(name) attention \($0)") }
    }
}

private enum Plant {
    case nothing
    /// PLANTED: nobody is sent to look at what a thread no longer takes.
    case notPassedOn
    /// PLANTED: a thread parks and looks for no stop that only it was there to take.
    case parksOnly
    /// PLANTED: the parent changes with the record on the old one's queue.
    case keptOnAChange
    /// PLANTED: `wait` lets go of the child with the record queued.
    case keptOnCollection
    /// PLANTED: the same, and the queue has no reference of its own.
    case freedWhileQueued
}

private struct Threads: SignalTarget {
    let words: Words
    let model: Model
    let plant: Plant

    mutating func firstThread() -> Int? { words.mask.isEmpty ? nil : 0 }
    mutating func thread(after name: Int) -> Int? { name + 1 < words.mask.count ? name + 1 : nil }
    mutating func standing(of name: Int) -> ThreadStanding {
        ThreadStanding(serial: UInt64(name) + 1, number: Int32(name), mask: SignalSet(low: words.mask[name].load()),
                       isParked: words.parked[name].load() != 0, isEnding: words.ending[name].load() != 0)
    }
    mutating func storeMask(_ mask: SignalSet, of name: Int) { words.mask[name].store(mask.low) }
    mutating func storeParked(_ isParked: Bool, of name: Int) { words.parked[name].store(isParked ? 1 : 0) }
    mutating func ask(_ name: Int, _ bits: Attention, _: inout Spinning) {
        _ = words.attention[name].bitwiseOr(bits.rawValue, ordering: .sequentiallyConsistent)
    }

    mutating func action(of signal: Signal) -> SignalAction {
        SignalAction(handler: signal == .stop ? 0 : 0x1000)
    }
    /// A thread's own queue is not modelled: nothing is sent to one.
    mutating func pending(of name: Int?) -> SignalSet {
        guard name == nil else { return .none }
        var set = SignalSet(low: words.pending.load())
        if words.records.load() != 0 { set.insert(.child) }
        return set
    }
    mutating func throwAway(_ signals: SignalSet, of name: Int?) {
        guard name == nil else { return }
        words.pending.store(words.pending.load() & ~signals.low)
        if signals.contains(.child) { words.records.store(0) }
    }
    mutating func dequeue(_ signal: Signal, of name: Int?) -> SignalInfo? {
        guard name == nil, pending(of: nil).contains(signal) else { return nil }
        if signal == .child {
            words.records.store(words.records.load() & (words.records.load() - 1))
        } else {
            words.pending.store(words.pending.load() & ~SignalSet(signal).low)
        }
        return SignalInfo(signal, .none)
    }

    var isStopped: Bool { words.stopped.load() != 0 }
    var isBorrowing: Bool { false }
    var realUser: UInt32 { 0 }
    mutating func stop(by signal: Signal) { words.stopped.store(UInt64(signal.rawValue)) }
    mutating func clearStop() { words.stopped.store(0) }
    mutating func takeUntoldStop() -> Signal? { nil }
    mutating func noteContinued() {}
    mutating func takeContinued() -> Bool { false }

    mutating func passOn(_ signals: SignalSet, _ spinning: inout Spinning) {
        if plant == .notPassedOn && model.mutated("nobody passes it on") { return }
        passOnToAnother(signals, &spinning)
    }
}

// MARK: Threads of one process

private func oneProcess(_ model: Model, threads: Int, parkedFrom: Int = .max) -> (CheckedWorld, Words) {
    let world = CheckedWorld(model)
    return (world, Words(model, world, "process", threads: threads, parkedFrom: parkedFrom))
}

private func locked(_ world: CheckedWorld, _ words: Words, _ body: (inout Spinning) -> Void) {
    var context = Sleepable()
    world.withLock(words.lock, &context) { spinning in body(&spinning) }
}

private func post(_ signal: Signal, _ world: CheckedWorld, _ target: Threads) {
    var target = target
    locked(world, target.words) { spinning in
        _ = target.post(signal, to: nil, current: 0, .none, &spinning) { state, _ in
            state.words.pending.store(state.words.pending.load() | SignalSet(signal).low)
        }
    }
}

/// Thread 1 waits to be asked, and takes what it is asked for. Thread 0, which a signal
/// goes to first, does `change` and never looks.
private func twoThreads(_ plant: Plant, _ change: @escaping (inout Threads, inout Spinning) -> Void) -> (Model) -> Void {
    { model in
        let (world, words) = oneProcess(model, threads: 2)
        let target = Threads(words: words, model: model, plant: plant)
        _ = model.thread("looks") {
            var target = target
            var isTaken = false
            while !isTaken {
                _ = words.attention[1].wait(ordering: .sequentiallyConsistent) { $0 != 0 }
                // Cleared before the look, so that a poster who comes later sets it again.
                _ = words.attention[1].exchange(0, ordering: .sequentiallyConsistent)
                locked(world, words) { spinning in
                    isTaken = target.takeSignal(for: 1, .none, &spinning)?.info.signal == user
                }
            }
        }
        _ = model.thread("changes") {
            var target = target
            locked(world, words) { spinning in change(&target, &spinning) }
        }
        _ = model.thread("posts") { post(user, world, target) }
        model.atEnd { words.pending.value == 0 ? nil : "a signal is left pending" }
    }
}

private func blocks(_ plant: Plant) -> (Model) -> Void {
    twoThreads(plant) { target, spinning in target.changeMask(of: 0, to: SignalSet(user), &spinning) }
}

private func ends(_ plant: Plant) -> (Model) -> Void {
    twoThreads(plant) { target, spinning in
        target.words.ending[0].store(1)
        _ = target.leave(0, .none, &spinning)
    }
}

private func parks(_ plant: Plant) -> (Model) -> Void {
    twoThreads(plant) { target, spinning in _ = target.park(0, .none, &spinning) }
}

/// One thread is parked already, the other parks, and a stop is posted.
private func stopAndPark(_ plant: Plant) -> (Model) -> Void {
    { model in
        let (world, words) = oneProcess(model, threads: 2, parkedFrom: 1)
        let target = Threads(words: words, model: model, plant: plant)
        _ = model.thread("parks") {
            var target = target
            locked(world, words) { spinning in
                if plant == .parksOnly && model.mutated("parks and looks for no stop") {
                    target.storeParked(true, of: 0)
                } else {
                    _ = target.park(0, .none, &spinning)
                }
            }
        }
        _ = model.thread("posts") { post(.stop, world, target) }
        model.atEnd { words.stopped.value != 0 ? nil : "nobody has taken the stop" }
    }
}

// MARK: The record

private let parent = 0, reaper = 1, child = 2

private final class Records {
    let model: Model
    let world: CheckedWorld
    let tree: CheckedWorld.Lock
    let processes: [Words]
    /// The child's parent and its stage, which the tree's lock guards.
    let parentOfChild, isZombie, isCollected: Plain<UInt64>
    /// The record's references: the child's, and a queue's. A `Ref`'s count is atomic.
    let references: Check.Atomic<UInt64>
    let news: Check.Atomic<UInt64>

    init(_ model: Model) {
        self.model = model
        world = CheckedWorld(model)
        tree = world.makeLock("tree", .object)
        processes = [Words(model, world, "parent", threads: 1), Words(model, world, "reaper", threads: 1),
                     Words(model, world, "child", threads: 0)]
        parentOfChild = model.plain("parent of the child", UInt64(parent))
        isZombie = model.plain("zombie")
        isCollected = model.plain("collected")
        references = model.atomic("references", 1)
        news = model.atomic("news")
    }

    /// PLANTED with `freedWhileQueued`: a queue names the record and does not count.
    func count(_ plant: Plant, by change: Int) {
        if plant == .freedWhileQueued && model.mutated("freed while queued") { return }
        if change > 0 {
            _ = references.wrappingAdd(1, ordering: .relaxed)
        } else {
            _ = references.wrappingSubtract(1, ordering: .acquiringAndReleasing)
        }
    }

    func withTree(_ body: (inout Family, inout Spinning) -> Void, _ plant: Plant) {
        var context = Sleepable()
        var family = Family(records: self, plant: plant)
        world.withLock(tree, &context) { spinning in body(&family, &spinning) }
    }

    /// The rule, and that nothing has lost its record.
    var wrong: String? {
        for (number, words) in processes.enumerated() where words.records.value != 0 {
            if isCollected.value != 0 { return "the record of a collected child is queued" }
            if number != Int(parentOfChild.value) { return "the record is on the queue of another than the parent" }
            if words.exiting.value != 0 { return "the record is on the queue of an exiting parent" }
        }
        return nil
    }
}

private struct Family: SignalFamily {
    let records: Records
    let plant: Plant

    mutating func parent(of member: Int) -> Int? { member == child ? Int(records.parentOfChild.load()) : nil }
    mutating func number(of member: Int) -> Int32 { Int32(member) }
    mutating func outside(_ member: Int) -> SignalCondition {
        records.processes[member].exiting.load() != 0 ? .exiting : .none
    }
    mutating func withSignals<R>(
        of member: Int, _ spinning: inout Spinning, _ body: (inout Family, inout Threads, inout Spinning) -> R
    ) -> R {
        var target = Threads(words: records.processes[member], model: records.model, plant: plant)
        var context = Sleepable()
        return records.world.withLock(target.words.lock, &context) { inner in body(&self, &target, &inner) }
    }
    mutating func wakeWaiters(of member: Int, _: inout Spinning) {
        if member == reaper { records.news.store(1, ordering: .releasing) }
    }
    mutating func wakeStopped(of member: Int, _ target: inout Threads, _: inout Spinning) {}

    mutating func isRecordQueued(_: Int, _ parent: inout Threads) -> Bool { parent.words.records.load() != 0 }
    mutating func writeRecord(_: Int, _ parent: inout Threads, _: SignalInfo) {
        records.model.expect(records.references.load(ordering: .relaxed) != 0, "a record that was freed is written")
    }
    mutating func queueRecord(_: Int, _ parent: inout Threads) {
        for other in records.processes where other !== parent.words {
            records.model.expect(other.records.value == 0, "the record is on two queues")
        }
        parent.words.records.store(1)
        records.count(plant, by: 1)
    }
    mutating func unqueueRecord(_: Int, _ parent: inout Threads) {
        if parent.words.records.load() == 0 { return }
        parent.words.records.store(0)
        records.count(plant, by: -1)
    }
    mutating func handRecord(_: Int, _: inout Threads, to next: Int) {}

    mutating func withdrawChildSignal(_ member: Int, _ spinning: inout Spinning) {
        if plant == .keptOnCollection && records.model.mutated("wait leaves it queued") { return }
        if plant == .freedWhileQueued && records.model.mutated("freed while queued") { return }
        takeRecordOff(member, &spinning)
    }
    mutating func moveChildSignal(_ member: Int, to next: Int, _ spinning: inout Spinning) {
        // PLANTED: nothing is done about the record.
        if plant == .keptOnAChange && records.model.mutated("the parent changes with it queued") { return }
        takeRecordAlong(member, to: next, &spinning)
    }
}

/// The dequeue of the parent's thread takes the record off, and so its reference.
private func takes(_ records: Records, _ plant: Plant) {
    var target = Threads(words: records.processes[parent], model: records.model, plant: plant)
    locked(records.world, target.words) { spinning in
        if target.takeSignal(for: 0, .none, &spinning) != nil { records.count(plant, by: -1) }
    }
}

/// A child that reports twice and ends; its parent, which takes `SIGCHLD` in one thread and
/// exits, or with `lives` only gives the child away; and who waits for it then.
private func parentAndChild(_ plant: Plant, lives: Bool) -> (Model) -> Void {
    { model in
        let records = Records(model)
        _ = model.thread("child") {
            records.withTree({ family, spinning in
                family.tellOfExit(child, .stopped, status: 1, &spinning)
            }, plant)
            records.withTree({ family, spinning in
                records.isZombie.store(1)
                family.tellOfExit(child, .exited, status: 2, &spinning)
            }, plant)
        }
        _ = model.thread("takes") { takes(records, plant) }
        _ = model.thread("parent") {
            if !lives {
                // Exit, step 2: both locks. Its queue is emptied, and it takes no more.
                records.withTree({ family, spinning in
                    family.withSignals(of: parent, &spinning) { _, target, _ in
                        target.words.exiting.store(1)
                        if target.words.records.load() != 0 { records.count(plant, by: -1) }
                        target.throwAwayEverywhere(.all)
                    }
                }, plant)
            }
            // Step 8, or the move of a debugger.
            records.withTree({ family, spinning in
                family.moveChildSignal(child, to: reaper, &spinning)
                records.parentOfChild.store(UInt64(reaper))
                if records.isZombie.load() != 0 {
                    family.tellParent(child, SignalInfo(.child, .exited), &spinning)
                    family.wakeWaiters(of: reaper, &spinning)
                }
            }, plant)
        }
        _ = model.thread("waits") {
            var isCollected = false
            while !isCollected {
                _ = records.news.wait(ordering: .acquiring) { $0 != 0 }
                _ = records.news.exchange(0, ordering: .acquiringAndReleasing)
                records.withTree({ family, spinning in
                    // It looks at the child again, as `wait` does: a stop wakes it too.
                    if records.isZombie.load() == 0 || records.parentOfChild.load() != UInt64(reaper) { return }
                    family.withdrawChildSignal(child, &spinning)
                    records.isCollected.store(1)
                    isCollected = true
                    let left = records.references.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue
                    model.expect(left != 0 || records.processes.allSatisfy { $0.records.value == 0 },
                                 "the record is freed while it is queued")
                }, plant)
            }
        }
        model.atEnd {
            if let wrong = records.wrong { return wrong }
            return records.references.value == 0 ? nil : "the record is never freed"
        }
    }
}

struct SignalModels {
    @Test func aThreadThatBlocksOrEndsOrParks() {
        verify("a signal and a thread that blocks it", nil, blocks(.nothing))
        verify("a signal and a thread that ends", nil, ends(.nothing))
        verify("a signal and a thread that parks", nil, parks(.nothing))
        verify("a stop and a thread that parks", nil, stopAndPark(.nothing))
    }

    @Test func theRecordAndAParent() {
        verify("the SIGCHLD record, with a parent that exits", nil, parentAndChild(.nothing, lives: false))
        verify("the SIGCHLD record, with a parent that gives the child away", nil,
               parentAndChild(.nothing, lives: true))
    }

    @Test func plantedBugsAreFound() {
        verify("a signal and a thread that blocks it", .deadlock, plant: "nobody passes it on", shorten: 0,
               blocks(.notPassedOn))
        verify("a signal and a thread that ends", .deadlock, plant: "nobody passes it on", shorten: 0,
               ends(.notPassedOn))
        verify("a signal and a thread that parks", .deadlock, plant: "nobody passes it on", shorten: 0,
               parks(.notPassedOn))
        verify("a stop and a thread that parks", .assertion, plant: "parks and looks for no stop", shorten: 0,
               stopAndPark(.parksOnly))
        verify("the SIGCHLD record", .assertion, plant: "the parent changes with it queued", shorten: 0,
               parentAndChild(.keptOnAChange, lives: true))
        verify("the SIGCHLD record", .assertion, plant: "wait leaves it queued", shorten: 0,
               parentAndChild(.keptOnCollection, lives: false))
        verify("the SIGCHLD record", .assertion, plant: "freed while queued", shorten: 0,
               parentAndChild(.freedWhileQueued, lives: false))
    }
}
