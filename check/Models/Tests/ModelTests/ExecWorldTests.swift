// SPDX-License-Identifier: BSD-2-Clause
// The checker's `ExecWorld`, on its own. The models of `threads` come with its code.
import Check
import CheckedWorld
import Core
import KernelFoundation
import Testing

/// Two threads of one CPU hand it to each other by `switchTo` alone.
private func twoThreads(toItself: Bool) -> (Model) -> Void {
    { model in
        let world = CheckedWorld(model)
        world.makeExec()
        let a = CheckedWorld.ref(0), b = CheckedWorld.ref(1)
        let turns = model.ghost()
        _ = world.makeThread("a") {
            world.masked { masked in
                let next = toItself ? a : b
                world[next].onCpu.store(CpuField.of(0), .relaxed)
                let left = world.switchTo(next, &masked)
                model.expect(left == b && world.currentThread() == a, "not where it should be")
                model.expect(world[b].priority.load(.relaxed) == 100, "not the words of b")
            }
            turns.store(turns.load() + 1)
        }
        _ = world.makeThread("b", priority: 100, mayRemain: { true }) {
            model.expect(world.currentThread() == b, "it runs as another")
            turns.store(turns.load() + 1)
            world.masked { masked in
                world[a].onCpu.store(CpuField.of(0), .relaxed)
                _ = world.switchTo(a, &masked)
            }
        }
        world.makeCPU(first: a)
        model.atEnd { turns.load() == 2 ? nil : "a thread did not run" }
    }
}

/// The rest of the world, once each: a timer in the CPU's heap, the wait for its interrupt,
/// and a choice for `random`.
private func timerAndChoice(_ model: Model) {
    let world = CheckedWorld(model)
    world.makeExec(random: [3, 5])
    let fired = model.ghost()
    var timer = TimerRef.none
    let thread = world.makeThread("idle") {
        model.expect([3, 5].contains(world.random()!), "no such number")
        world.masked { masked in
            world.withLock(world[cpu: 0].timers.lock, &masked) { _ in world[cpu: 0].timers.insert(world, timer, at: 10) }
            world.setTimer(at: 10)
            while fired.load() == 0 { world.idleWait(&masked) }
        }
        model.expect(world.now() == 10, "too early")
    }
    world.makeCPU(first: thread)
    timer = world.makeTimer(home: 0)
    model.interrupt(onCPU: 0) {
        if world.timerFires() {
            var context = InInterrupt()
            world.withLock(world[cpu: 0].timers.lock, &context) { _ in
                if world[cpu: 0].timers.takeDue(world, now: world.now()) != nil { fired.store(1) }
            }
        }
    }
}

@Suite struct ExecWorldTests {
    @Test func threadsSwitch() {
        verify("two threads by switchTo", nil, twoThreads(toItself: false))
        verify("two threads by switchTo, to itself", .badSwitch, twoThreads(toItself: true))
    }

    @Test func timersAndChoices() {
        verify("timer and choice", nil, timerAndChoice)
    }
}
