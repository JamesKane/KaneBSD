// SPDX-License-Identifier: BSD-2-Clause
//
// The CPUs of the models of docs/lld/threads.md, "Tests": their threads, their interrupts,
// and a value with a wait list under a spin lock. What runs in them is the kernel's
// `Exec<CheckedWorld>`. The kernel's own shells around it are written for the kernel only,
// so three of them are written again here: what a new thread does as it arrives
// (`threadArrives`), what an interrupt does (Interrupts.swift), and the end of a thread
// (`exitThread`). No model says anything about the kernel's copies of those.
import Arch
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

/// Which paths a model took, in any of its executions. A model that passes without having
/// gone a way says nothing about it.
final class Paths {
    private(set) var taken: Set<String> = []
    func took(_ way: String) { taken.insert(way) }
}

final class Rig {
    let model: Model
    let world: CheckedWorld
    var exec: Exec<CheckedWorld> { Exec(world) }
    private var cpus = 0

    init(_ model: Model, exited: @escaping (ThreadRef) -> Void = { _ in },
         fired: @escaping (TimerRef) -> Void = { _ in }, saved: @escaping (ThreadRef) -> Void = { _ in }) {
        self.model = model
        world = CheckedWorld(model)
        world.makeExec(exited: exited, fired: fired, saved: saved)
        world.timersAreLocal = true
    }

    // MARK: Threads and CPUs, in the setup closure

    /// A thread. One that does not begin on a CPU arrives there as a new thread does.
    /// `mayRemain` for one that the model lets sleep for ever.
    func thread(_ name: String, priority: UInt8 = 120, bound: Int? = nil, runsOn: Int? = nil, queuedOn: Int? = nil,
                lastCpu: Int? = nil, mayRemain: (() -> Bool)? = nil, _ body: @escaping () -> Void) -> ThreadRef {
        world.makeThread(name, priority: priority, boundTo: bound, runsOn: runsOn, queuedOn: queuedOn,
                         lastCpu: lastCpu, mayRemain: mayRemain) { [unowned self] in
            if runsOn == nil { arrive() }
            body()
        }
    }

    /// A thread that ends with the kernel's last switch, so that others may have its CPU.
    func ending(_ name: String, priority: UInt8 = 120, bound: Int? = nil, runsOn: Int? = nil, queuedOn: Int? = nil,
                _ body: @escaping () -> Void) -> ThreadRef {
        let ended = model.ghost()
        return thread(name, priority: priority, bound: bound, runsOn: runsOn, queuedOn: queuedOn,
                      mayRemain: { ended.load() != 0 }) { [unowned self] in
            body()
            ended.store(1)
            exit()
        }
    }

    /// The idle thread of a CPU: the kernel's loop. It is the CPU's first when `isFirst`.
    func idle(_ cpu: Int, isFirst: Bool = false) -> ThreadRef {
        world.makeThread("idle \(cpu)", priority: 255, boundTo: cpu, runsOn: isFirst ? cpu : nil, idleOf: cpu,
                         mayRemain: { true }) { [unowned self] in
            if !isFirst { arrive() }
            exec.idleLoop()
        }
    }

    /// The next CPU, with an interrupt handler.
    func cpu(first: ThreadRef) {
        let number = world.makeCPU(first: first)
        cpus += 1
        model.interrupt(onCPU: number) { [unowned self] in world.handling { interrupted() } }
    }

    /// After the CPUs: the preemption check, and the last look at the state.
    func finish(_ wrong: @escaping () -> String?) {
        model.afterInterrupt { [unowned self] in exec.beforeReturn() }
        // The one strong reference to the rig: it lasts as long as the execution.
        model.atEnd { self.world.queuesAreWrong(atEnd: true) ?? wrong() }
    }

    // MARK: What the kernel's shells do

    /// `threadArrives`: the other side of the first switch to a new thread.
    private func arrive() {
        let left = CheckedWorld.ref(model.switchedFrom()!)
        world.masked { exec.finishSwitch(left, &$0) }
        model.enableInterrupts()
        exec.preemptIfAsked(drawing: false)
    }

    /// The last of `exitThread`.
    func exit() {
        world.masked { masked in
            world[world.currentThread()].state.store(ThreadState.dead.rawValue, .relaxed)
            exec.reschedule(.exit, &masked)
        }
        model.expect(false, "a thread that had ended ran again")
    }

    /// Interrupts.swift. An interrupt is the hardware timer's, or another CPU's, or both.
    private func interrupted() {
        var context = InInterrupt()
        let kinds = world.takeKinds()
        // With something else to do, the timer may have fired already, or not yet.
        if world.timerIsSet && (kinds.rawValue == 0 || model.choose(2) == 1) && world.timerFires() {
            exec.fireDue(now: world.now(), &context)
        }
        if kinds.contains(.timers) { exec.setHardwareTimer(&context) }
        if kinds.contains(.reschedule) { exec.askedToReschedule(&context) }
        // It is still to fire.
        if world.timerIsSet { model.sendInterrupt(toCPU: model.currentCPU()) }
    }
}

// MARK: A value with a wait list

struct Guarded: Waitable, ~Copyable {
    typealias Threads = CheckedWorld
    let waiters: WaitQueue<CheckedWorld>
    let value: CheckedWorld.Plain
}

/// What `SpinLock<Value: Waitable>` is in the kernel.
final class Object: WaitLock {
    unowned let world: CheckedWorld
    let lock: CheckedWorld.Lock
    var guarded: Guarded

    init(_ world: CheckedWorld, _ initial: UInt64 = 0) {
        self.world = world
        lock = world.makeLock("object", .object)
        guarded = Guarded(waiters: WaitQueue(world), value: world.makePlain("value", initial))
    }

    func locked(_ context: inout Sleepable, next: (borrowing Bool, inout Masked) -> Void,
                _ body: (inout Guarded, inout Spinning) -> Bool) -> Bool {
        world.withLock(lock, &context, thenMasked: next) { body(&guarded, &$0) }
    }

    func withLock<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Guarded, inout Spinning) -> R) -> R {
        world.withLock(lock, &context) { body(&guarded, &$0) }
    }

    func withLock<R>(_ body: (inout Guarded, inout Spinning) -> R) -> R {
        var context = Sleepable()
        return withLock(&context, body)
    }

    /// Under the lock: a value, and one waiter or all woken.
    func set(_ value: UInt64, all: Bool = false) {
        withLock { guarded, spinning in
            guarded.value.store(value)
            if all {
                guarded.waiters.wakeAll(world, &spinning)
            } else {
                guarded.waiters.wakeOne(world, &spinning)
            }
        }
    }

    /// Sleeps with `Exec.wait` until the value is not 0. False when `deadline` came first.
    func waitUntilSet(deadline: UInt64? = nil) -> Bool {
        var context = Sleepable()
        do throws(Errno) {
            let _: Bool = try Exec(world).wait(self, &context, reason: waitReason("model"), deadline: deadline) {
                guarded, _ in guarded.value.load() != 0 ? true : nil
            }
            return true
        } catch {
            return false
        }
    }
}

/// What must be so of a thread once a wait of its own has ended: nothing has it.
func expectLeft(_ rig: Rig) {
    let me = rig.world.currentThread()
    rig.model.expect(!rig.world.isListed(me), "still on a wait list after its wait")
    rig.model.expect(!rig.world.isArmed(TimerRef(of: me)), "its timer is still armed after its wait")
    rig.model.expect(rig.world.waitState(me) == WaitState.none.rawValue, "its wait word was left")
}
