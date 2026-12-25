// SPDX-License-Identifier: BSD-2-Clause
// The model "Idle" of docs/lld/threads.md, Tests: `idleLoop` and `idleOnce`, with a wake-up
// as a CPU goes idle, from another CPU and from its own `finishSwitch`.
//
// Bounded by its own threads, and of every execution within that. There is no timer: a lost wake-up is a thread that never
// runs.
//
// The hardware's part, `sti; hlt` and `wfi`, is the checker's `idleWait`.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private enum Wake {
    /// CPU 1 makes a thread ready for CPU 0 as that goes idle.
    case remote
    /// A thread of CPU 0 ends, and as it does so another is made ready there, by
    /// `finishSwitch` on the idle thread's own CPU: without an interrupt.
    case local
    /// CPU 1 makes a thread ready that may run anywhere, while it runs a better one: CPU 0,
    /// which goes idle, must see it or be told.
    case elsewhere
}

private func goingIdle(_ paths: Paths, _ wake: Wake) -> (Model) -> Void {
    { model in
        var rig: Rig!
        var object: Object!
        // The thread that waits to be made ready, and is not queued.
        var woken = ThreadRef.none
        var first = ThreadRef.none
        let makeReady = {
            var context = Sleepable()
            object.withLock(&context) { _, spinning in
                // Under the lock, since what comes before a thread's first step is run as
                // the model is set up.
                if wake == .remote {
                    paths.took(rig.world.timesWaited(cpu: 0) == 0 ? "woken before CPU 0 waits" : "woken after CPU 0 waited")
                }
                rig.exec.makeReady(woken, &spinning)
            }
        }
        rig = Rig(model, exited: { left in
            if wake != .local || left != first { return }
            paths.took("made ready by finishSwitch")
            makeReady()
        })
        object = Object(rig.world)
        let done: Atomic<UInt64> = model.atomic("done")
        woken = rig.ending("woken", bound: wake == .elsewhere ? nil : 0) {
            paths.took("ran on CPU \(model.currentCPU())")
            done.store(1, ordering: .releasing)
        }
        // CPU 0 goes idle as this ends. Its idle thread picks it first, and so is in its loop
        // when it comes back.
        first = rig.ending("first", priority: 100, bound: 0, queuedOn: 0) {}
        let idle = rig.idle(0, isFirst: true)
        var others: [ThreadRef] = []
        switch wake {
        case .local:
            break
        case .remote:
            others.append(rig.thread("waker", runsOn: 1) { makeReady() })
        case .elsewhere:
            _ = rig.idle(1)
            others.append(rig.thread("busy", priority: 40, bound: 1, runsOn: 1) {
                done.wait(ordering: .acquiring) { $0 == 1 }
            })
            others.append(rig.thread("waker", runsOn: 2) { makeReady() })
        }
        rig.cpu(first: idle)
        for thread in others { rig.cpu(first: thread) }
        rig.finish { nil }
    }
}

@Suite struct IdleModels {
    @Test func holds() {
        let paths = Paths()
        verify("woken from another CPU", nil, goingIdle(paths, .remote))
        verify("woken by finishSwitch", nil, goingIdle(paths, .local))
        verify("work elsewhere", nil, goingIdle(paths, .elsewhere))
        #expect(paths.taken.isSuperset(of: [
            "made ready by finishSwitch", "ran on CPU 0", "woken before CPU 0 waits", "woken after CPU 0 waited",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("woken from another CPU", .deadlock, plant: "interrupts on before the wait", shorten: 0,
               goingIdle(paths, .remote))
        verify("woken by finishSwitch", .deadlock, plant: "own queue not looked at", shorten: 0, goingIdle(paths, .local))
    }
}
