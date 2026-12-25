// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// One CPU with its idle thread, a second on request, and a thread with a program that runs
/// on CPU 0, in a world where one thread runs at a time.
private struct Rig {
    let world = HostWorld()
    var exec: Exec<HostWorld> { Exec(world) }
    var idle: [ThreadRef] = []
    let me: ThreadRef

    init(cpus: Int = 1) {
        for cpu in 0..<cpus {
            world.addCpu()
            let thread = world.addThread(priority: 255, boundTo: cpu)
            idle.append(thread)
            world[cpu: cpu].idleThread.store(thread.rawValue)
            world[cpu: cpu].isScheduling.store(1)
            world[thread].onCpu.store(CpuField.of(cpu))
            world.state.current[cpu] = thread
        }
        me = world.addThread()
        world[me].onCpu.store(CpuField.of(0))
        world[me].lastCpu.store(CpuField.of(0))
        world.state.current[0] = me
        world.state.programs = [me.rawValue]
    }

    func post(_ bits: Attention, to thread: ThreadRef, from cpu: Int = 0) {
        let was = world.state.cpu
        let lock = world.makeLock("process", .object)
        world.state.cpu = cpu
        world.masked { masked in world.withLock(lock, &masked) { exec.post(bits, to: thread, &$0) } }
        world.state.cpu = was
    }
}

private struct Box: Waitable, ~Copyable {
    var value = 0
    let waiters: WaitQueue<HostWorld>
}

private struct Outcome: Equatable {
    var value: Int? = nil
    var end: WaitEnd? = nil
    var asked = 0
    var switches = 0
}

/// Waits for the box's value. Each time the thread is away, the next of `meanwhile` runs, on
/// behalf of the idle thread, which then switches back.
private func sleep(_ rig: Rig, _ box: borrowing SpinLock<Box>, deadline: UInt64?, endsFor: EndsFor,
                   meanwhile: [() -> Void] = []) -> Outcome {
    var context = unsafe Sleepable()
    var outcome = Outcome()
    var left = meanwhile[...]
    func arrange() {
        guard let next = left.popFirst() else { return }
        rig.world.state.onSwitch = {
            outcome.switches += 1
            next()
            rig.world.masked { rig.exec.reschedule(.yield, &$0) }
            // After the switch back, so that it is the next sleep that runs it.
            arrange()
        }
    }
    arrange()
    do throws(WaitEnd) {
        outcome.value = try rig.exec.wait(box, &context, reason: waitReason("test"), deadline: deadline, endsFor: endsFor) {
            box, _ -> Int? in
            outcome.asked += 1
            return box.value == 0 ? nil : box.value
        }
    } catch {
        outcome.end = error
    }
    return outcome
}

/// The thread is on no list, its timer in no heap, and its word is left as it was found.
private func expectLeft(_ rig: Rig) {
    #expect(rig.world[rig.me].wait.load(.relaxed) == WaitState.none.rawValue)
    #expect(rig.world[rig.me].isListed.load() == 0)
    #expect(rig.world[TimerRef(of: rig.me)].isArmed.load() == 0)
}

@Suite struct AttentionTests {
    @Test func theWordHasTheStateAndTheMask() {
        let word = WaitState.waiting(endsFor: EndsFor.signals.bits)
        #expect(WaitState.state(word) == WaitState.waiting.rawValue)
        #expect(WaitState.mask(word) == 15)
        #expect(WaitState.waiting(endsFor: 0) == WaitState.waiting.rawValue)
        #expect(EndsFor.never.bits == 0 && EndsFor.end.bits == 4)
    }

    @Test func aPostEndsAWaitAndTheThreadLeavesAllItWasIn() {
        let rig = Rig()
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        rig.world.state.onLook = {
            expectLeft(rig)
            #expect(rig.exec.ownAttention() == .signal)
            return .interrupted(restart: true)
        }
        let outcome = sleep(rig, box, deadline: 500, endsFor: .signals, meanwhile: [{
            #expect(rig.world[rig.me].wait.load(.relaxed) == WaitState.waiting(endsFor: EndsFor.signals.bits))
            rig.post(.signal, to: rig.me)
            #expect(rig.world[rig.me].wait.load(.relaxed) == WaitState.interrupted.rawValue)
            // The timer does not wake it twice.
            var interrupt = unsafe InInterrupt()
            rig.world.state.clock = 500
            rig.exec.fireDue(now: 500, &interrupt)
            #expect(rig.world[cpu: 0].queue.count.load(.relaxed) == 1)
        }])
        // The time is over too, but it was interrupted first.
        #expect(outcome == Outcome(end: .interrupted(restart: true), asked: 2, switches: 1))
        expectLeft(rig)
    }

    @Test func theConditionIsAskedOnceMoreBeforeTheLook() {
        let rig = Rig()
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        var context = unsafe Sleepable()
        let outcome = sleep(rig, box, deadline: nil, endsFor: .signals, meanwhile: [{
            rig.post(.signal, to: rig.me)
            box.withLock(&context) { box, spinning in
                box.value = 3
                // It finds the thread on the list, and does not wake it twice.
                let woke = box.waiters.wakeOne(rig.world, &spinning)
                #expect(!woke)
            }
        }])
        #expect(outcome == Outcome(value: 3, asked: 2, switches: 1))
        #expect(rig.exec.ownAttention() == .signal)
        expectLeft(rig)
    }

    @Test func aBitThatIsThereAlreadyKeepsTheThreadAwake() {
        let rig = Rig()
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        var looks = 0
        rig.world.state.onLook = {
            looks += 1
            expectLeft(rig)
            return .interrupted(restart: false)
        }
        rig.exec.setOwnAttention(.signal)
        let outcome = sleep(rig, box, deadline: 500, endsFor: .signals, meanwhile: [{ Issue.record("it slept") }])
        rig.world.state.onSwitch = nil
        #expect(outcome == Outcome(end: .interrupted(restart: false), asked: 1, switches: 0))
        #expect(looks == 1)
        expectLeft(rig)
    }

    @Test func itWaitsAgainWithTheSameDeadline() {
        let rig = Rig()
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        rig.world.state.onLook = {
            rig.exec.clearOwnAttention(.stop)
            rig.world.state.clock = 100
            return .waitAgain
        }
        let outcome = sleep(rig, box, deadline: 500, endsFor: .signals, meanwhile: [
            { rig.post(.stop, to: rig.me) },
            {
                #expect(rig.world[TimerRef(of: rig.me)].deadline.load() == 500)
                rig.world.state.clock = 500
                var interrupt = unsafe InInterrupt()
                rig.exec.fireDue(now: 500, &interrupt)
            },
        ])
        // Asked: before each sleep, after the interruption, and after the time.
        #expect(outcome == Outcome(end: .timedOut, asked: 4, switches: 2))
        #expect(rig.exec.ownAttention() == .none)
        expectLeft(rig)
    }

    @Test func onlyTheBitsOfTheMaskEndAWait() {
        let rig = Rig()
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        rig.world.state.onLook = { .interrupted(restart: false) }
        let outcome = sleep(rig, box, deadline: nil, endsFor: .end, meanwhile: [{
            let word = rig.world[rig.me].wait.load(.relaxed)
            rig.post(.signal, to: rig.me)
            #expect(rig.world[rig.me].wait.load(.relaxed) == word)
            rig.post(.end, to: rig.me)
        }])
        #expect(outcome == Outcome(end: .interrupted(restart: false), asked: 2, switches: 1))
    }

    @Test func aThreadWithoutAProgramHasNoAttention() {
        let rig = Rig()
        rig.world.state.programs = []
        rig.exec.setOwnAttention(.signal)
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        var context = unsafe Sleepable()
        let outcome = sleep(rig, box, deadline: nil, endsFor: .signals, meanwhile: [{
            #expect(rig.world[rig.me].wait.load(.relaxed) == WaitState.waiting.rawValue)
            rig.post(.end, to: rig.me)
            box.withLock(&context) { box, spinning in
                box.value = 1
                let woke = box.waiters.wakeOne(rig.world, &spinning)
                #expect(woke)
            }
        }])
        #expect(outcome == Outcome(value: 1, asked: 2, switches: 1))
    }

    @Test func aWakerWakesAWaitThatHasAMask() {
        let rig = Rig()
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        var context = unsafe Sleepable()
        let outcome = sleep(rig, box, deadline: nil, endsFor: .signals, meanwhile: [{
            box.withLock(&context) { box, spinning in
                box.value = 1
                let woke = box.waiters.wakeOne(rig.world, &spinning)
                #expect(woke)
            }
        }])
        #expect(outcome == Outcome(value: 1, asked: 2, switches: 1))
        expectLeft(rig)
    }

    @Test func aThreadThatRunsElsewhereIsInterrupted() {
        let rig = Rig(cpus: 2)
        rig.post(.signal, to: rig.me, from: 0)
        #expect(rig.world.state.interrupts.isEmpty)
        rig.post(.signal, to: rig.me, from: 1)
        #expect(rig.world.state.interrupts.map(\.cpu) == [0])
        #expect(rig.world.state.interrupts.map(\.kind) == [.reschedule])
        // One that runs nowhere sees the bit when it is picked.
        let asleep = rig.world.addThread()
        rig.post(.signal, to: asleep, from: 1)
        #expect(rig.world.state.interrupts.count == 1)
        #expect(rig.world[asleep].attention.load(.relaxed) == Attention.signal.rawValue)
    }

    @Test func aThreadClearsAndSetsItsOwn() {
        let rig = Rig()
        rig.exec.setOwnAttention(.signal | .mask)
        rig.exec.setOwnAttention(.end)
        rig.exec.clearOwnAttention(.signal | .stop)
        #expect(rig.exec.ownAttention() == .mask | .end)
    }
}
