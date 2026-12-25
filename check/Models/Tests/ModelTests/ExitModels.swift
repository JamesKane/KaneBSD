// SPDX-License-Identifier: BSD-2-Clause
// The model "Exit" of docs/lld/threads.md, Tests: a thread that ends while it is joined,
// after a wait with a deadline. The kernel's `Exec.wait`, `reschedule(.exit)` and
// `finishSwitch`, and `world.exited`.
//
// Bounded by its own threads and within one preemption: with two it is over a million
// states, which is a minute.
//
// The rest of Exit.swift is written for the kernel's world only: `exitThread`, `bury`, the
// reaper's `reap` and `release`, `join` and `sleepThread`. Their order is written again
// here: the end of `run` wakes the joiner; dead, then the last switch; the thread that
// comes next hands it to the reaper; and only then is the stack given back. No model says
// anything about the kernel's copies, nor about the references that are dropped. The joiner
// and the reaper are one thread here.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private enum Free {
    case afterFinishSwitch
    /// PLANTED: the stack is given back as soon as the join has returned.
    case afterJoin
}

private func joined(_ paths: Paths, deadline: UInt64?, free: Free = .afterFinishSwitch) -> (Model) -> Void {
    { model in
        // The thread's stack: its registers are written there as it is switched away, and
        // the reaper writes it over.
        let stack: Plain<UInt64> = model.plain("stack")
        var rig: Rig!
        var event: Object!, ending: Object!, graveyard: Object!
        var thread = ThreadRef.none
        rig = Rig(model, exited: { left in
            guard left == thread else { return }
            paths.took("handed to the reaper")
            graveyard.set(1)
        }, saved: { current in
            if current == thread { stack.store(stack.load() + 1) }
        })
        rig.world.allAreBound = true
        event = Object(rig.world)
        ending = Object(rig.world)
        graveyard = Object(rig.world)
        let ended = model.ghost()
        thread = rig.thread("thread", bound: 0, runsOn: 0, mayRemain: { ended.value != 0 }) { [unowned rig] in
            let world = rig!.world
            if event.waitUntilSet(deadline: deadline) {
                paths.took("woken")
            } else {
                paths.took("timed out")
            }
            expectLeft(rig!)
            // `exitThread`.
            ending.set(1, all: true)
            ended.store(1)
            world.masked { masked in
                world[thread].state.store(ThreadState.dead.rawValue, .relaxed)
                rig!.exec.reschedule(.exit, &masked)
            }
            model.expect(false, "a thread that had ended ran again")
        }
        let idle = rig.idle(0)
        let joiner = rig.thread("joiner", bound: 1, runsOn: 1) { [unowned rig] in
            let world = rig!.world
            event.set(1)
            _ = ending.waitUntilSet()
            paths.took(world.state(thread) == ThreadState.dead.rawValue ? "joined a dead one" : "joined before the end")
            if free == .afterFinishSwitch { _ = graveyard.waitUntilSet() }
            stack.store(0)
            if free == .afterJoin { return }
            model.expect(world.state(thread) == ThreadState.dead.rawValue, "it is not dead")
            model.expect(world.queuedOn(thread) == nil, "an ended thread is in a run queue")
            model.expect(!world.isListed(thread), "an ended thread is on a wait list")
            model.expect(!world.isArmed(TimerRef(of: thread)), "an ended thread's timer is armed")
        }
        _ = rig.idle(1)
        rig.cpu(first: thread)
        rig.cpu(first: joiner)
        _ = idle
        rig.finish { nil }
    }
}

@Suite struct ExitModels {
    @Test func holds() {
        let paths = Paths()
        verify("joined, after a wait with a deadline", nil, preemptions: 1, joined(paths, deadline: 10))
        #expect(paths.taken.isSuperset(of: [
            "woken", "timed out", "handed to the reaper", "joined a dead one", "joined before the end",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("the stack given back before finishSwitch", .race, shorten: 0, preemptions: 1,
               joined(paths, deadline: 10, free: .afterJoin))
    }
}
