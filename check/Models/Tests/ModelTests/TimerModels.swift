// SPDX-License-Identifier: BSD-2-Clause
// The model "Timer" of docs/lld/threads.md, Tests: `arm`, `stop`, `fireDue` and the heap,
// for a timer that is no thread's, whose home is CPU 0.
//
// Each model is bounded by its own threads and by how often `fire` arms again, and is of
// every execution within that. A timer that is set fires at any step after it, or at none for as
// long as the search likes, on a clock that only timers move.
//
// The kernel's `Timer`, the node in memory of its own and the call of `Body.fire` are
// written for the kernel only: no model says anything about them, nor that `arm` panics for
// an object that the timer is no field of, or `deinit` for a timer that is armed.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private enum Story {
    /// CPU 0 arms. CPU 1 stops it and then writes over the object.
    case stop
    /// `fire` arms it again, while CPU 1 stops it.
    case again
    /// CPU 0 arms, and CPU 1 moves it to an earlier time, which CPU 0 must hear of, and
    /// then stops it.
    case move
}

private func timers(_ paths: Paths, _ story: Story) -> (Model) -> Void {
    { model in
        var timer = TimerRef.none
        // What `fire` works on, and what whoever stops the timer then frees.
        let object: Plain<UInt64> = model.plain("object")
        let armed: Atomic<UInt64> = model.atomic("armed")
        let stopped = model.ghost(), fired = model.ghost()
        var rig: Rig!
        rig = Rig(model, fired: { [unowned model] due in
            var context = InInterrupt()
            model.expect(due == timer, "not the timer")
            model.expect(stopped.load() == 0, "fire runs after stop has returned")
            object.store(object.load() + 1)
            fired.store(fired.load() + 1)
            paths.took("fired")
            if story == .again, fired.load() == 1 {
                if rig.exec.arm(timer, at: rig.world.now(), &context) {
                    paths.took("armed again from fire")
                } else {
                    paths.took("arm refused while stopping")
                }
            }
            object.store(object.load() + 1)
        })
        rig.world.timersAreLocal = false
        let world = rig.world
        let owner = rig.thread("owner", runsOn: 0) { [unowned world] in
            var context = Sleepable()
            _ = Exec(world).arm(timer, at: 10, &context)
            armed.store(1, ordering: .releasing)
        }
        let stopper = rig.thread("stopper", runsOn: 1) { [unowned world] in
            armed.wait(ordering: .acquiring) { $0 == 1 }
            var context = Sleepable()
            if story == .move {
                _ = Exec(world).arm(timer, at: 5, &context)
                paths.took("moved")
            }
            let before = fired.load()
            Exec(world).stop(timer, &context)
            if fired.load() != before { paths.took("stop waited for fire") }
            stopped.store(1)
            // Frees the object: a race, if `fire` is still at it.
            object.store(0)
            model.expect(!world.isArmed(timer), "armed after stop")
        }
        rig.cpu(first: owner)
        rig.cpu(first: stopper)
        timer = world.makeTimer(home: 0)
        rig.finish { [unowned world] in
            if world.isArmed(timer) { return "the timer is left armed" }
            if object.value != 0 { return "the object was written after it was freed" }
            return nil
        }
    }
}

@Suite struct TimerModels {
    @Test func holds() {
        let paths = Paths()
        verify("arm, fire and stop", nil, timers(paths, .stop))
        verify("fire arms again, and stop", nil, timers(paths, .again))
        verify("moved from the other CPU, and stopped", nil, timers(paths, .move))
        #expect(paths.taken.isSuperset(of: [
            "fired", "moved", "stop waited for fire", "armed again from fire", "arm refused while stopping",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("arm, fire and stop", .race, plant: "stop does not wait", shorten: 0,
               timers(paths, .stop))
        verify("fire arms again, and stop", .assertion, plant: "arm accepted while stopping", shorten: 0,
               timers(paths, .again))
    }
}
