// SPDX-License-Identifier: BSD-2-Clause
// The model "Switch" of docs/lld/threads.md, Tests: `reschedule`, `finishSwitch`,
// `makeReady` and the idle loop, with a thread that is woken while it switches away.
//
// Each model is bounded by its own threads and has no timer. With two CPUs it is of every
// execution. With three it is of those within two preemptions only: every value that a load
// may read and every point where an interrupt is taken, but not every order of the CPUs'
// steps. With two idle CPUs an execution is also cut off when they have taken the thread
// from each other more than once.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

/// What a third CPU does: nothing, as there is none; it runs a thread that ends, and then
/// looks for work as it goes idle; or it is idle from the start.
private enum Third { case none, looking, idle }

private enum Sleeps {
    case exec
    /// PLANTED, a copy of the sleep of `Exec.wait` without a deadline, with one step
    /// changed: it yields, so step 2 of the switch puts the blocked thread into the queue.
    case yielding
}

private func sleep(_ rig: Rig, _ object: Object, _ how: Sleeps) {
    if how == .exec {
        _ = object.waitUntilSet()
        return
    }
    let world = rig.world
    let me = world.currentThread()
    while true {
        var context = Sleepable()
        let sleeps = object.locked(&context, next: { sleeps, masked in
            // CHANGED: `.block`.
            if copy sleeps { rig.exec.reschedule(.yield, &masked) }
        }) { guarded, _ in
            world[me].wait.store(WaitState.none.rawValue, .relaxed)
            if guarded.value.load() != 0 { return false }
            world[me].wait.store(WaitState.waiting.rawValue, .relaxed)
            world[me].state.store(ThreadState.waiting.rawValue, .relaxed)
            guarded.waiters.append(world, me)
            return true
        }
        if !sleeps { return }
    }
}

/// `sleeper` on CPU 0 waits for what `waker` on CPU 1 sets. With `hog`, CPU 0 has a better
/// thread that runs until the sleeper has run again, so only another CPU can run it.
private func switching(_ paths: Paths, third: Third, hog: Bool, sleeps: Sleeps = .exec) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        rig.world.takings = 1
        let object = Object(rig.world)
        let done: Atomic<UInt64> = model.atomic("done")
        let sleeper = rig.ending("sleeper", runsOn: 0) { [unowned rig] in
            sleep(rig, object, sleeps)
            var context = Sleepable()
            let value = object.withLock(&context) { guarded, _ in guarded.value.load() }
            model.expect(value == 1, "woken, and nothing is there")
            expectLeft(rig)
            paths.took("ran again on CPU \(model.currentCPU())")
            done.store(1, ordering: .releasing)
        }
        // With the hog, CPU 0 never goes idle: it needs no idle thread.
        if hog {
            _ = rig.thread("hog", priority: 100, bound: 0, queuedOn: 0) { done.wait(ordering: .acquiring) { $0 == 1 } }
        } else {
            _ = rig.idle(0)
        }
        let waker = rig.thread("waker", runsOn: 1) { [unowned rig] in
            object.withLock { guarded, spinning in
                if rig.world.isListed(sleeper) {
                    paths.took(rig.world.onCpu(sleeper) == nil ? "woken after it left" : "woken while it switches away")
                }
                guarded.value.store(1)
                guarded.waiters.wakeOne(rig.world, &spinning)
            }
        }
        var other: ThreadRef?
        switch third {
        case .none: break
        case .looking:
            other = rig.ending("busy", runsOn: 2) {}
            _ = rig.idle(2)
        case .idle:
            other = rig.idle(2, isFirst: true)
        }
        rig.cpu(first: sleeper)
        rig.cpu(first: waker)
        if let other { rig.cpu(first: other) }
        rig.finish { object.guarded.waiters.isEmptyForEnd(rig, [sleeper]) }
    }
}

@Suite struct SwitchModels {
    @Test func holds() {
        let paths = Paths()
        verify("woken while it switches away", nil, switching(paths, third: .none, hog: false))
        verify("a third CPU looks for work", nil, preemptions: 2, switching(paths, third: .looking, hog: true))
        verify("a third CPU is idle", nil, preemptions: 2, switching(paths, third: .idle, hog: true))
        verify("two idle CPUs", nil, preemptions: 2, switching(paths, third: .idle, hog: false))
        #expect(paths.taken.isSuperset(of: [
            "woken while it switches away", "woken after it left", "ran again on CPU 0", "ran again on CPU 2",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        let taken = switching(paths, third: .idle, hog: true)
        verify("a third CPU is idle", .deadlock, plant: "no last look", shorten: 0, preemptions: 2, taken)
        verify("a third CPU is idle", .race, plant: "on cpu cleared before the switch", shorten: 0, preemptions: 2, taken)
        verify("a third CPU is idle", .race, plant: "on cpu cleared relaxed", shorten: 0, preemptions: 2, taken)
        verify("a third CPU is idle", .race, plant: "on cpu ignored when taking", shorten: 0, preemptions: 2, taken)
        verify("a third CPU is idle", .assertion, plant: "ignored by makeReady", shorten: 0, preemptions: 2, taken)
        verify("a blocked thread inserted by step 2", .assertion, shorten: 0,
               switching(paths, third: .none, hog: false, sleeps: .yielding))
    }
}
