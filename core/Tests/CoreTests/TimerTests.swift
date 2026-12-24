// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// Each cell of the table of docs/lld/threads.md, Time, in the host's world: the CPU is
/// whichever `state.cpu` says, and "while `fire` runs" is between `takeDue` and `endFiring`.
@Suite struct TimerTests {
    private let world: HostWorld
    private let exec: Exec<HostWorld>

    init() {
        world = HostWorld()
        world.addCpu()
        world.addCpu()
        exec = Exec(world)
        world.state.clock = 100
    }

    private func timer(on cpu: Int = 0) -> TimerRef {
        let timer = world.addTimer()
        exec.setHome(timer, cpu)
        return timer
    }

    private func arm(_ timer: TimerRef, at deadline: UInt64) -> Bool {
        var context = Sleepable()
        return exec.arm(timer, at: deadline, &context)
    }

    private func tryStop(_ timer: TimerRef) -> Bool {
        var context = Sleepable()
        return exec.tryStop(timer, &context)
    }

    private func isArmed(_ timer: TimerRef) -> Bool { world[timer].isArmed.load() == 1 }
    private func phase(_ timer: TimerRef) -> TimerPhase { TimerPhase(rawValue: world[timer].phase.load())! }
    private func first(_ cpu: Int = 0) -> UInt64? { world[cpu: cpu].timers.firstDeadline(world) }
    private var hardware: UInt64? { world.state.hardwareTimer[0] }
    private var interrupted: [Int] { world.state.interrupts.filter { $0.kind == .timers }.map(\.cpu) }

    /// Takes the due one and leaves it firing.
    private func begin(at time: UInt64) -> TimerRef? {
        world.state.clock = time
        var context = InInterrupt()
        if case .fire(let timer) = exec.takeDue(now: time, &context) { return timer }
        return nil
    }

    private func end(_ timer: TimerRef) {
        var context = InInterrupt()
        exec.endFiring(timer, &context)
    }

    private func fireDue(at time: UInt64) {
        world.state.clock = time
        var context = InInterrupt()
        exec.fireDue(now: time, &context)
    }

    private func setSlice(_ end: UInt64, asked: Bool = false, cpu: Int = 0) {
        var context = Sleepable()
        world.withLock(world[cpu: cpu].queue.lock, &context) { _ in world[cpu: cpu].queue.sliceEnd.store(end) }
        world[cpu: cpu].needsReschedule.store(asked ? 1 : 0, .relaxed)
    }

    // MARK: Idle

    @Test func idleIsArmed() {
        let timer = timer()
        #expect(exec.isIdle(timer))
        #expect(arm(timer, at: 500))
        #expect(isArmed(timer) && phase(timer) == .idle && first() == 500 && hardware == 500)
        #expect(!exec.isIdle(timer))
    }

    @Test func idleIsNotStopped() {
        let timer = timer()
        #expect(tryStop(timer))
        #expect(exec.isIdle(timer) && first() == nil)
    }

    // MARK: Armed

    @Test func armedMoves() {
        let one = timer(), two = timer()
        _ = arm(one, at: 500)
        _ = arm(two, at: 600)
        #expect(arm(two, at: 300))
        #expect(first() == 300 && hardware == 300)
        #expect(arm(two, at: 900))
        #expect(first() == 500 && hardware == 500)
        #expect(isArmed(one) && isArmed(two))
    }

    @Test func armedComesDue() {
        let timer = timer()
        _ = arm(timer, at: 500)
        fireDue(at: 499)
        #expect(world.state.fired == [] && isArmed(timer) && hardware == 500)
        fireDue(at: 500)
        #expect(world.state.fired == [timer] && exec.isIdle(timer) && hardware == nil)
    }

    @Test func armedIsStopped() {
        let one = timer(), two = timer()
        _ = arm(one, at: 500)
        _ = arm(two, at: 600)
        #expect(tryStop(one))
        #expect(exec.isIdle(one) && first() == 600 && hardware == 600)
        #expect(tryStop(two))
        #expect(first() == nil && hardware == nil)
    }

    // MARK: Firing

    @Test func firingReturnsToIdle() {
        let timer = timer()
        _ = arm(timer, at: 500)
        #expect(begin(at: 500) == timer)
        #expect(!isArmed(timer) && phase(timer) == .firing && !exec.isIdle(timer))
        #expect(world[timer].home.load(.relaxed) & timerIsFiring != 0)
        end(timer)
        #expect(exec.isIdle(timer))
    }

    @Test func firingIsArmedAgain() {
        let timer = timer()
        _ = arm(timer, at: 500)
        #expect(begin(at: 500) == timer)
        #expect(arm(timer, at: 800))
        #expect(phase(timer) == .armedAgain && !isArmed(timer) && first() == nil)
        // The last of two counts.
        #expect(arm(timer, at: 700))
        end(timer)
        #expect(phase(timer) == .idle && isArmed(timer) && first() == 700)
    }

    @Test func firingIsStopped() {
        let timer = timer()
        _ = arm(timer, at: 500)
        #expect(begin(at: 500) == timer)
        // Armed again first: stopping takes that back.
        #expect(arm(timer, at: 800))
        #expect(!tryStop(timer))
        #expect(phase(timer) == .stopping)
        #expect(!arm(timer, at: 900))
        // A second look while it still runs changes nothing.
        #expect(!tryStop(timer))
        end(timer)
        // Refused until whoever stops has seen it.
        #expect(!arm(timer, at: 900) && !isArmed(timer))
        #expect(world[timer].home.load(.relaxed) & timerIsFiring == 0)
        #expect(tryStop(timer))
        #expect(exec.isIdle(timer) && first() == nil)
        #expect(arm(timer, at: 900))
    }

    // MARK: Deadlines that have passed

    @Test func aDeadlineIsNeverInThePast() {
        let timer = timer()
        _ = arm(timer, at: 0)
        #expect(world[timer].deadline.load() == 101 && hardware == 101)
    }

    /// So one pass does not call what it has just called.
    @Test func armedForNowByFireWaitsForTheNextPass() {
        let timer = timer()
        _ = arm(timer, at: 200)
        #expect(begin(at: 200) == timer)
        #expect(arm(timer, at: 200))
        end(timer)
        #expect(begin(at: 200) == nil && first() == 201)
        #expect(begin(at: 201) == timer)
    }

    @Test func allThatAreDueFireInOrder() {
        let timers = ([700, 300, 500, 900, 400] as [UInt64]).map { at in
            let timer = timer()
            _ = arm(timer, at: at)
            return timer
        }
        fireDue(at: 700)
        #expect(world.state.fired == [timers[1], timers[4], timers[2], timers[0]])
        #expect(first() == 900 && hardware == 900)
    }

    // MARK: Two CPUs

    @Test func anotherCpuIsAskedWhenItsFirstDeadlineChanges() {
        let one = timer(), two = timer()
        world.state.cpu = 1
        _ = arm(one, at: 500)
        #expect(interrupted == [0] && first(0) == 500 && first(1) == nil)
        _ = arm(two, at: 600)
        #expect(interrupted == [0])
        _ = arm(two, at: 400)
        #expect(interrupted == [0, 0])
        _ = arm(two, at: 450)
        #expect(interrupted == [0, 0, 0])
        #expect(world.state.hardwareTimer == [nil, nil])
        // What the interrupt does there.
        world.state.cpu = 0
        var context = InInterrupt()
        exec.setHardwareTimer(&context)
        #expect(hardware == 450)
        // Stopping from afar leaves the hardware, and asks nothing.
        world.state.cpu = 1
        #expect(tryStop(two))
        #expect(interrupted == [0, 0, 0] && hardware == 450 && first(0) == 500)
    }

    @Test func armedAndStoppedFromAfarWhileItFires() {
        let timer = timer()
        _ = arm(timer, at: 500)
        #expect(begin(at: 500) == timer)
        world.state.cpu = 1
        #expect(arm(timer, at: 800))
        #expect(interrupted == [])
        #expect(!tryStop(timer))
        world.state.cpu = 0
        end(timer)
        world.state.cpu = 1
        #expect(tryStop(timer) && exec.isIdle(timer) && first(0) == nil)
    }

    // MARK: The hardware and the slice

    @Test func theHardwareIsSetForTheEarlierOfTimerAndSlice() {
        var context = Sleepable()
        let timer = timer()
        _ = arm(timer, at: 500)
        setSlice(300)
        world.pinned(&context) { exec.setHardwareTimer(&$0) }
        #expect(hardware == 300)
        setSlice(800)
        world.pinned(&context) { exec.setHardwareTimer(&$0) }
        #expect(hardware == 500)
        _ = tryStop(timer)
        #expect(hardware == 800)
        setSlice(.max)
        world.pinned(&context) { exec.setHardwareTimer(&$0) }
        #expect(hardware == nil)
    }

    @Test func aSliceThatIsOverIsAskedForOnce() {
        setSlice(150)
        fireDue(at: 150)
        #expect(world[cpu: 0].needsReschedule.load(.relaxed) == Asked.slice && hardware == nil)
        // Not yet asked for: the hardware must still bring it.
        var context = Sleepable()
        setSlice(120)
        world.pinned(&context) { exec.setHardwareTimer(&$0) }
        #expect(hardware == 120)
    }

    // MARK: A thread's own

    private func thread(waiting: Bool = true) -> ThreadRef {
        let thread = world.addThread()
        if waiting { world[thread].wait.store(WaitState.waiting.rawValue, .relaxed) }
        return thread
    }

    private func armOwn(at deadline: UInt64) {
        var context = Sleepable()
        let object = world.makeLock("object", .object)
        world.withLock(object, &context) { exec.armOwnTimer(at: deadline, &$0) }
    }

    private func removeOwn() {
        var context = Sleepable()
        exec.removeOwnTimer(&context)
    }

    @Test func aThreadsTimerTimesItOut() {
        let thread = thread()
        world.state.current[0] = thread
        armOwn(at: 500)
        #expect(first() == 500 && hardware == 500)
        fireDue(at: 500)
        #expect(world[thread].wait.load(.relaxed) == WaitState.timedOut.rawValue)
        #expect(world.state.fired == [] && first() == nil)
        // Nothing is left to remove.
        removeOwn()
        #expect(!isArmed(TimerRef(of: thread)))
    }

    @Test func aThreadThatWasWokenStaysWoken() {
        let thread = thread()
        world.state.current[0] = thread
        armOwn(at: 500)
        world[thread].wait.store(WaitState.woken.rawValue, .relaxed)
        fireDue(at: 500)
        #expect(world[thread].wait.load(.relaxed) == WaitState.woken.rawValue)
    }

    @Test func aThreadRemovesItsTimerWhereItLeftIt() {
        let thread = thread()
        world.state.current[0] = thread
        // Never armed.
        removeOwn()
        armOwn(at: 500)
        removeOwn()
        #expect(first() == nil && hardware == nil)
        removeOwn()
        // It sleeps on one CPU and wakes on the other.
        armOwn(at: 600)
        world.state.cpu = 1
        world.state.current[1] = thread
        removeOwn()
        #expect(first(0) == nil && world.state.hardwareTimer == [600, nil])
        // And arms there the next time.
        armOwn(at: 700)
        #expect(first(1) == 700 && first(0) == nil && world.state.hardwareTimer[1] == 700)
    }
}
