// SPDX-License-Identifier: BSD-2-Clause
// The model "Priority" of docs/lld/threads.md, Tests: `setPriority` against `makeReady`,
// against the pick of `reschedule`, and against an idle CPU that takes the thread away.
//
// Each model is bounded by its own threads and has no timer. The cases against an insert and
// a pick are of every execution; those against a move are within a bound on preemptions.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private enum Change {
    case exec
    /// PLANTED, a copy of `Exec.setPriority` with one step changed: whether the thread is
    /// still in that queue is not looked at again under its lock. The comparison with what
    /// runs there, and what follows for the current thread, are left out: the changer is
    /// another thread.
    case blind
    /// PLANTED, the same copy with that look, and with `remove` and `insert` for `move`.
    case reinserted
}

/// What a sleep lock or a change of the base priority does: under the lending lock.
private func setPriority(_ rig: Rig, _ thread: ThreadRef, _ priority: UInt64, _ how: Change,
                         seen: (_ isQueued: Bool) -> Void = { _ in }) {
    let world = rig.world
    var context = Sleepable()
    world.withLock(world.lending.lock, &context) { spinning in
        world[thread].basePriority.store(priority, .relaxed)
        seen(world.queuedOn(thread) != nil)
        if how == .exec { return rig.exec.setPriority(thread, to: priority, &spinning) }
        world[thread].priority.store(priority, .sequentiallyConsistent)
        let queued = world[thread].queuedOn.load(.sequentiallyConsistent)
        guard let cpu = CpuField.cpu(queued) else { return }
        world.withLock(world[cpu: cpu].queue.lock, &spinning.self) { _ in
            // CHANGED: no look at `queuedOn` here.
            if how == .reinserted, world.queuedOn(thread) != cpu { return }
            if world[thread].queuedPriority.load() == priority { return }
            if world.queuedOn(thread) != cpu { world.abandon("removed from a queue that it is not in") }
            world[cpu: cpu].queue.remove(world, thread, priority: world[thread].queuedPriority.load())
            world[thread].queuedPriority.store(priority)
            world[cpu: cpu].queue.insert(world, thread, priority: priority, first: false)
        }
    }
}

/// If it is in a queue, it is in that of its priority.
private func settled(_ rig: Rig, _ thread: ThreadRef, _ priority: UInt64) -> String? {
    if rig.world.priority(thread) != priority { return "the priority is \(rig.world.priority(thread))" }
    if rig.world.queuedOn(thread) != nil, rig.world.queuedPriority(thread) != priority {
        return "queued under \(rig.world.queuedPriority(thread)), and its priority is \(priority)"
    }
    return nil
}

/// CPU 0 runs a thread that is better than all, and ends. CPU 1 changes the priority of a
/// thread that CPU 2 makes ready for CPU 0.
private func againstAnInsert(_ paths: Paths, to priority: UInt64) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let lock = rig.world.makeLock("object", .object)
        let thread = rig.thread("thread", bound: 0, mayRemain: { true }) {}
        let busy = rig.thread("busy", priority: 40, runsOn: 0) {}
        let changer = rig.thread("changer", runsOn: 1) {
            setPriority(rig, thread, priority, .exec) {
                paths.took($0 ? "changed while queued" : "changed before the insert")
            }
        }
        let inserter = rig.thread("inserter", runsOn: 2) {
            var context = Sleepable()
            rig.world.withLock(lock, &context) { rig.exec.makeReady(thread, &$0) }
        }
        rig.cpu(first: busy)
        rig.cpu(first: changer)
        rig.cpu(first: inserter)
        rig.finish { [unowned rig] in
            if rig.world.queuedOn(thread) != 0 { return "it is not in the queue" }
            return settled(rig, thread, priority)
        }
    }
}

/// CPU 0 runs a thread that ends, and picks the other, whose priority CPU 1 changes.
private func againstAPick(_ paths: Paths, to priority: UInt64, _ how: Change = .exec) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        rig.world.watchQueueMoves { paths.took("it left the queue between the look and the lock") }
        let changed = model.ghost()
        var thread = ThreadRef.none
        thread = rig.ending("thread", bound: 0, queuedOn: 0) { [unowned rig] in
            paths.took(changed.load() != 0 ? "picked after the change" : "picked before the change was done")
            _ = rig
        }
        let first = rig.ending("first", runsOn: 0) {}
        _ = rig.idle(0)
        let changer = rig.thread("changer", runsOn: 1) {
            setPriority(rig, thread, priority, how)
            changed.store(1)
        }
        rig.cpu(first: first)
        rig.cpu(first: changer)
        rig.finish { [unowned rig] in settled(rig, thread, priority) }
    }
}

/// CPU 0 keeps a better thread running, so the idle CPU 2 takes the other one away while
/// CPU 1 changes its priority.
private func againstAMove(_ paths: Paths, to priority: UInt64, _ how: Change = .exec) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        rig.world.watchQueueMoves { paths.took("it left the queue between the look and the lock") }
        let done: Atomic<UInt64> = model.atomic("done")
        let thread = rig.ending("thread", queuedOn: 0) {
            paths.took("ran on CPU \(model.currentCPU())")
            done.store(1, ordering: .releasing)
        }
        let busy = rig.ending("busy", priority: 40, runsOn: 0) { done.wait(ordering: .acquiring) { $0 == 1 } }
        // For CPU 0 once both have run, which a better thread may bring about on CPU 2.
        _ = rig.idle(0)
        let changer = rig.thread("changer", runsOn: 1) { setPriority(rig, thread, priority, how) }
        let idle = rig.idle(2, isFirst: true)
        rig.cpu(first: busy)
        rig.cpu(first: changer)
        rig.cpu(first: idle)
        rig.finish { [unowned rig] in settled(rig, thread, priority) }
    }
}

@Suite struct PriorityModels {
    @Test func holds() {
        let paths = Paths()
        verify("a change against an insert, better", nil, againstAnInsert(paths, to: 60))
        verify("a change against an insert, worse", nil, againstAnInsert(paths, to: 200))
        verify("a change against a pick, better", nil, againstAPick(paths, to: 60))
        verify("a change against a pick, worse", nil, againstAPick(paths, to: 200))
        // Better than what CPU 0 runs, so that CPU is told of it.
        verify("a change against a move", nil, preemptions: 2, againstAMove(paths, to: 30))
        #expect(paths.taken.isSuperset(of: [
            "changed before the insert", "changed while queued", "picked after the change",
            "picked before the change was done", "it left the queue between the look and the lock", "ran on CPU 2",
        ]), "\(paths.taken)")
    }

    /// The thread stays behind a better one of its CPU, so an idle CPU has to find it. PLANTED:
    /// a change that takes it out of the queue and puts it in again, as the kernel did until
    /// this model failed. The count is then 0 for a moment, and an idle CPU that looks just
    /// then waits for an interrupt that nobody sends.
    @Test func aChangeDoesNotHideAThreadFromAnIdleCpu() {
        let paths = Paths()
        verify("a change against a move, behind a better one", nil, preemptions: 2, againstAMove(paths, to: 60))
        #expect(paths.taken.contains("ran on CPU 2"), "\(paths.taken)")
        verify("a change by remove and insert", .deadlock, preemptions: 2, againstAMove(Paths(), to: 60, .reinserted))
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("a change against an insert, better", .assertion, plant: "queued on read relaxed", shorten: 0,
               againstAnInsert(paths, to: 60))
        verify("not looked at again under the lock", .assertion, shorten: 0, againstAPick(paths, to: 60, .blind))
    }
}
