// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// CPUs with their idle threads, in a world where one thread runs at a time.
private struct Rig {
    let world = HostWorld()
    var exec: Exec<HostWorld> { Exec(world) }
    var idle: [ThreadRef] = []

    init(cpus: Int = 1) {
        for cpu in 0..<cpus {
            world.addCpu()
            let thread = world.addThread(priority: 255, boundTo: cpu)
            idle.append(thread)
            world[cpu: cpu].idleThread.store(thread.rawValue)
            world[cpu: cpu].isScheduling.store(1)
            world[cpu: cpu].isIdle.store(1)
            world[thread].onCpu.store(CpuField.of(cpu))
            world.state.current[cpu] = thread
        }
    }

    func current(_ cpu: Int = 0) -> ThreadRef { world.state.current[cpu] }
    func queued(_ cpu: Int = 0) -> UInt64 { world[cpu: cpu].queue.count.load(.relaxed) }
    func asked(_ cpu: Int = 0) -> UInt64 { world[cpu: cpu].needsReschedule.load(.relaxed) }

    /// From `cpu`.
    func makeReady(_ thread: ThreadRef, from cpu: Int = 0) {
        world.state.cpu = cpu
        let lock = world.makeLock("object", .object)
        world.masked { masked in world.withLock(lock, &masked) { exec.makeReady(thread, &$0) } }
    }

    func reschedule(_ why: SwitchReason, on cpu: Int = 0) {
        world.state.cpu = cpu
        world.masked { exec.reschedule(why, &$0) }
    }

    func setPriority(_ thread: ThreadRef, _ priority: UInt64, from cpu: Int = 0) {
        world.state.cpu = cpu
        world.masked { masked in
            world.withLock(world.lending.lock, &masked) { exec.setPriority(thread, to: priority, &$0) }
        }
    }

    /// A new thread that runs on `cpu`.
    func running(_ priority: UInt8, on cpu: Int = 0) -> ThreadRef {
        let thread = world.addThread(priority: priority, boundTo: cpu)
        makeReady(thread, from: cpu)
        reschedule(.preempted, on: cpu)
        precondition(current(cpu) == thread)
        world[thread].boundTo.store(CpuField.none, .relaxed)
        return thread
    }
}

private struct Box: Waitable, ~Copyable {
    var value = 0
    let waiters: WaitQueue<HostWorld>
}

@Suite struct RunQueueTests {
    /// Against arrays, one for each list.
    @Test(arguments: [4, 40, 200]) func agreesWithArrays(_ limit: Int) {
        let world = HostWorld()
        let queue = RunQueue(world)
        var random = SystemRandomNumberGenerator()
        var idle = (0..<limit).map { _ in world.addThread() }
        var lists = [[(thread: ThreadRef, priority: UInt64)]](repeating: [], count: 64)
        var isRight = true
        func best(_ accept: (ThreadRef) -> Bool) -> ThreadRef? {
            for list in 0..<64 {
                if let place = lists[list].firstIndex(where: { accept($0.thread) }) { return lists[list].remove(at: place).thread }
            }
            return nil
        }
        for _ in 0..<20_000 {
            switch Int.random(in: 0..<7, using: &random) {
            case 0, 1:
                guard let thread = idle.popLast() else { continue }
                // Often the same lists, so that they get long.
                let priority = UInt64.random(in: 0...255, using: &random) / (Bool.random() ? 32 : 1)
                let first = Bool.random()
                world[thread].queuedPriority.store(priority)
                // Some may not move.
                world[thread].onCpu.store(Bool.random() ? CpuField.of(0) : CpuField.none)
                queue.insert(world, thread, priority: priority, first: first)
                let list = Int(priority / 4)
                lists[list].insert((thread, priority), at: first ? 0 : lists[list].count)
            case 2:
                let taken = queue.takeBest(world)
                if taken != best({ _ in true }) { isRight = false }
                if let taken { idle.append(taken) }
            case 3:
                let taken = queue.takeForOther(world)
                if taken != best({ world[$0].onCpu.load(.relaxed) == CpuField.none }) { isRight = false }
                if let taken { idle.append(taken) }
            case 4:
                let all = lists.flatMap { $0 }
                guard let (thread, priority) = all.randomElement() else { continue }
                queue.remove(world, thread, priority: priority)
                lists[Int(priority / 4)].removeAll { $0.thread == thread }
                idle.append(thread)
            case 5:
                let all = lists.flatMap { $0 }
                let index = Int.random(in: 0...all.count, using: &random)
                let taken = queue.takeAt(world, index)
                if taken != (index < all.count ? all[index].thread : nil) { isRight = false }
                if let taken {
                    for list in 0..<64 { lists[list].removeAll { $0.thread == taken } }
                    idle.append(taken)
                }
            default:
                let running = UInt64.random(in: 0...256, using: &random)
                let first = lists.firstIndex { !$0.isEmpty }
                if queue.bestPriority() != first.map({ UInt64($0) * 4 }) { isRight = false }
                if (queue.slice(world, running: running) != nil) != (first.map { UInt64($0) <= running / 4 } ?? false) {
                    isRight = false
                }
            }
            if queue.count.load(.relaxed) != UInt64(lists.reduce(0) { $0 + $1.count }) { isRight = false }
            if !isRight { break }
        }
        #expect(isRight)
    }

    @Test func preemptionIsByList() {
        let queue = RunQueue(HostWorld())
        #expect(queue.shouldPreempt(running: 120, by: 119) && !queue.shouldPreempt(running: 120, by: 121))
        #expect(!queue.shouldPreempt(running: 123, by: 120) && queue.shouldPreempt(running: 256, by: 255))
    }
}

@Suite struct SwitchTests {
    @Test func aBetterThreadAsksAnEqualOneGetsASliceAndAWorseOneWaits() {
        let rig = Rig()
        let running = rig.running(120)
        rig.world.state.clock = 1000
        rig.makeReady(rig.world.addThread(priority: 160))
        #expect(rig.asked() == 0 && rig.world[cpu: 0].queue.sliceEnd.load() == .max)
        rig.makeReady(rig.world.addThread(priority: 121))
        #expect(rig.asked() == Asked.timer && rig.world[cpu: 0].queue.sliceEnd.load() == 1100)
        let better = rig.world.addThread(priority: 100)
        rig.makeReady(better)
        #expect(rig.asked() & Asked.preempt != 0 && rig.current() == running)
        rig.reschedule(.preempted)
        #expect(rig.current() == better && rig.asked() == 0 && rig.queued() == 3)
        #expect(rig.world[running].onCpu.load(.relaxed) == CpuField.none)
    }

    @Test func thePreemptedOneGoesFirstAndTheOneThatYieldsLast() {
        let rig = Rig()
        let a = rig.running(120)
        let b = rig.world.addThread(priority: 120), c = rig.world.addThread(priority: 120)
        rig.makeReady(b)
        rig.makeReady(c)
        rig.reschedule(.preempted)
        #expect(rig.current() == a)
        rig.reschedule(.yield)
        #expect(rig.current() == b)
        rig.reschedule(.yield)
        #expect(rig.current() == c)
        rig.reschedule(.yield)
        #expect(rig.current() == a)
        rig.reschedule(.block)
        #expect(rig.current() == b && rig.queued() == 1)
    }

    @Test func theSliceEndsAtItsTime() {
        let rig = Rig()
        _ = rig.running(120)
        rig.makeReady(rig.world.addThread(priority: 120))
        rig.world.state.clock = 99
        var context = unsafe InInterrupt()
        rig.exec.fireDue(now: rig.world.now(), &context)
        #expect(rig.asked() & Asked.slice == 0 && rig.world.state.hardwareTimer[0] == 100)
        rig.world.state.clock = 100
        rig.exec.fireDue(now: rig.world.now(), &context)
        #expect(rig.asked() & Asked.slice != 0 && rig.world.state.hardwareTimer[0] == nil)
    }

    /// Without what is left of a slice, `b` would never run.
    @Test func aThreadThatIsPreemptedOftenStillGivesWayToItsEquals() {
        let rig = Rig()
        let a = rig.running(120)
        let b = rig.world.addThread(priority: 120), better = rig.world.addThread(priority: 100)
        rig.makeReady(b)
        for clock in stride(from: 40, through: 80, by: 40) as StrideThrough<UInt64> {
            rig.world.state.clock = clock
            rig.makeReady(better)
            rig.reschedule(.preempted)
            #expect(rig.current() == better)
            rig.reschedule(.block)
            #expect(rig.current() == a && rig.world[cpu: 0].queue.sliceEnd.load() == 100)
        }
        rig.world.state.clock = 120
        rig.makeReady(better)
        rig.reschedule(.preempted)
        rig.reschedule(.block)
        #expect(rig.current() == b && rig.world[cpu: 0].queue.sliceEnd.load() == 220)
    }

    @Test func aChangedPriorityMovesAThreadAndItsOwnLetsABetterOneIn() {
        let rig = Rig()
        let me = rig.running(120)
        let a = rig.world.addThread(priority: 160), b = rig.world.addThread(priority: 172)
        rig.makeReady(a)
        rig.makeReady(b)
        rig.setPriority(b, 130)
        #expect(rig.asked() == 0 && rig.world[b].queuedPriority.load() == 130 && rig.queued() == 2)
        rig.setPriority(me, 200)
        #expect(rig.asked() & Asked.preempt != 0)
        rig.reschedule(.preempted)
        #expect(rig.current() == b)
        rig.setPriority(a, 80)
        #expect(rig.asked() & Asked.preempt != 0 && rig.world[a].priority.load(.relaxed) == 80)
        rig.setPriority(rig.world.addThread(), 90)    // in no queue
        #expect(rig.queued() == 2)
    }

    @Test func wakingPlacesAThreadAndAsksOtherCpus() {
        let rig = Rig(cpus: 3)
        _ = rig.running(120, on: 0)
        // To an idle CPU, which is asked.
        let a = rig.world.addThread(priority: 160)
        rig.makeReady(a, from: 0)
        #expect(rig.queued(1) == 1 && rig.world.state.interrupts.contains { $0 == (1, .reschedule) })
        rig.reschedule(.preempted, on: 1)
        #expect(rig.current(1) == a)
        // To the CPU that it is bound to, which is busy: an idle one is asked to take nothing.
        rig.world.state.interrupts = []
        let bound = rig.world.addThread(priority: 160, boundTo: 1)
        rig.makeReady(bound, from: 0)
        // It is an equal of what runs there, so that one is only asked to watch the time.
        #expect(rig.queued(1) == 1 && rig.world.state.interrupts.map(\.kind) == [.timers])
        // One that may move, into a busy queue: an idle CPU is asked.
        rig.world.state.interrupts = []
        let free = rig.world.addThread(priority: 100)
        rig.world[free].onCpu.store(CpuField.of(1), .relaxed)
        rig.makeReady(free, from: 0)
        #expect(rig.queued(1) == 2 && rig.world.state.interrupts.map(\.cpu) == [1])
        rig.world[free].onCpu.store(CpuField.none, .relaxed)
        let other = rig.world.addThread(priority: 100)
        rig.world[other].lastCpu.store(CpuField.of(0), .relaxed)
        rig.world[cpu: 2].isIdle.store(0)
        rig.world.state.interrupts = []
        rig.makeReady(other, from: 0)
        #expect(rig.queued(0) == 1)    // the last, with none idle
    }

    @Test func anIdleCpuTakesWhatMayMove() {
        let rig = Rig(cpus: 2)
        _ = rig.running(120, on: 0)
        rig.world[cpu: 1].isIdle.store(0)
        let bound = rig.world.addThread(priority: 120, boundTo: 0)
        let leaving = rig.world.addThread(priority: 120)
        rig.world[leaving].onCpu.store(CpuField.of(0), .relaxed)
        let free = rig.world.addThread(priority: 130)
        rig.world[free].lastCpu.store(CpuField.of(0), .relaxed)
        rig.makeReady(bound)
        rig.makeReady(leaving)
        rig.makeReady(free)
        #expect(rig.queued(0) == 3)
        rig.world.state.cpu = 1
        rig.world.masked { rig.exec.idleOnce(&$0) }
        #expect(rig.queued(0) == 2 && rig.queued(1) == 1)
        rig.world.masked { rig.exec.idleOnce(&$0) }
        #expect(rig.current(1) == free && rig.queued(1) == 0)
    }

    @Test func aThreadThatEndsIsHandedOnAfterTheSwitch() {
        let rig = Rig()
        let thread = rig.running(120)
        rig.reschedule(.exit)
        #expect(rig.current() == rig.idle[0] && rig.world.state.exited == [thread])
        #expect(rig.world[cpu: 0].queue.leftIsDead.load() == 0)
    }

    @Test func pinnedThreadsAreNotPreempted() {
        let rig = Rig()
        let me = rig.running(120)
        rig.exec.pin()
        let better = rig.world.addThread(priority: 100)
        rig.makeReady(better)
        rig.exec.preemptIfAsked()
        rig.exec.beforeReturn()
        #expect(rig.current() == me)
        rig.exec.unpin()
        #expect(rig.current() == better)
    }

    @Test func randomPreemptionTakesAnyReadyThread() {
        let rig = Rig()
        let a = rig.running(100)
        let b = rig.world.addThread(priority: 120), c = rig.world.addThread(priority: 140)
        rig.makeReady(b)
        rig.makeReady(c)
        // 8 draws a yield, and takes the third of the three, though it is the worst.
        rig.world.state.random = 8
        rig.exec.preemptIfAsked()
        #expect(rig.current() == c && rig.queued() == 2)
        // The second of three.
        rig.world.state.random = 1
        rig.reschedule(.yield)
        #expect(rig.current() == b && rig.current() != a)
    }
}

@Suite struct WaitTests {
    /// Runs `meanwhile` while the waiting thread is away, on behalf of the idle thread, which
    /// then switches back.
    private func sleep(_ rig: Rig, _ box: borrowing SpinLock<Box>, deadline: UInt64?,
                       meanwhile: @escaping () -> Void) -> (value: Int?, asked: Int) {
        var context = unsafe Sleepable()
        var asked = 0
        rig.world.state.onSwitch = {
            meanwhile()
            rig.reschedule(.yield)
        }
        do throws(Errno) {
            let value = try rig.exec.wait(box, &context, reason: waitReason("test"), deadline: deadline) { box, _ -> Int? in
                asked += 1
                return box.value == 0 ? nil : box.value
            }
            return (value, asked)
        } catch {
            #expect(error == .ETIMEDOUT)
            return (nil, asked)
        }
    }

    @Test func aWakeUpEndsAWaitAndTakesTheTimerAway() {
        let rig = Rig()
        let me = rig.running(120)
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        var context = unsafe Sleepable()
        let result = sleep(rig, box, deadline: 500) {
            #expect(rig.current() == rig.idle[0] && rig.world[me].wait.load(.relaxed) == WaitState.waiting.rawValue)
            box.withLock(&context) { box, spinning in
                box.value = 7
                #expect(box.waiters.wakeOne(rig.world, &spinning))
            }
        }
        #expect(result.value == 7 && result.asked == 2 && rig.current() == me)
        #expect(rig.world[me].wait.load(.relaxed) == WaitState.none.rawValue)
        #expect(rig.world[TimerRef(of: me)].isArmed.load() == 0 && rig.world[me].isListed.load() == 0)
        #expect(rig.world[me].reason.load(.relaxed) == 0x74736574)
    }

    @Test func aTimeOutEndsAWaitAndLeavesTheList() {
        let rig = Rig()
        let me = rig.running(120)
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        var context = unsafe Sleepable()
        let result = sleep(rig, box, deadline: 500) {
            rig.world.state.clock = 500
            var interrupt = unsafe InInterrupt()
            rig.exec.fireDue(now: rig.world.now(), &interrupt)
            // A waker that comes late finds it on the list, and does not wake it twice.
            let woke = box.withLock(&context) { box, spinning in box.waiters.wakeOne(rig.world, &spinning) }
            #expect(!woke && rig.queued() == 1)
        }
        #expect(result.value == nil && result.asked == 2 && rig.current() == me && rig.queued() == 0)
        let isEmpty = box.withLock(&context) { box, _ in box.waiters.isEmpty }
        #expect(isEmpty && rig.world[TimerRef(of: me)].isArmed.load() == 0)
    }

    @Test func aDeadlineThatHasPassedDoesNotSleep() {
        let rig = Rig()
        _ = rig.running(120)
        rig.world.state.clock = 10
        let box = SpinLock(Box(waiters: WaitQueue(rig.world)))
        let result = sleep(rig, box, deadline: 10) { Issue.record("it slept") }
        #expect(result.value == nil && result.asked == 1)
    }

    @Test func theBestPriorityIsWokenFirstAndTheOldestAmongEquals() {
        let rig = Rig()
        let list = WaitQueue(rig.world)
        let threads = [140, 120, 100, 120, 100].map { rig.world.addThread(priority: UInt8($0)) }
        for thread in threads {
            rig.world[thread].wait.store(WaitState.waiting.rawValue, .relaxed)
            list.append(rig.world, thread)
        }
        // One timed out meanwhile: the next is woken instead.
        rig.world[threads[2]].wait.store(WaitState.timedOut.rawValue, .relaxed)
        let lock = rig.world.makeLock("object", .object)
        var woken: [ThreadRef] = []
        rig.world.masked { masked in
            rig.world.withLock(lock, &masked) { spinning in
                for _ in 0..<2 {
                    #expect(list.wakeOne(rig.world, &spinning))
                    woken += threads.filter { rig.world[$0].queuedOn.load(.relaxed) != 0 && !woken.contains($0) }
                }
                list.wakeAll(rig.world, &spinning)
            }
        }
        #expect(woken == [threads[4], threads[1]])
        #expect(list.isEmpty && rig.queued() == 4 && rig.world[threads[2]].queuedOn.load(.relaxed) == 0)
    }
}
