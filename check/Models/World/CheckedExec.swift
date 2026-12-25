// SPDX-License-Identifier: BSD-2-Clause
//
// What the code of `threads` needs of the checker's world, over its `switchTo`, `idleWait`
// and `afterInterrupt`.
//
// Threads and CPUs are made with `makeThread` and `makeCPU`, timers with `makeTimer`, all in
// the setup closure. A thread's handle is its number in the model plus one, doubled, so it
// is even and not `none`. Time is a number that only timers move: a CPU that sets its timer
// gets an interrupt some time later, and `timerFires`, in its handler, lets the time pass
// to what the timer was set to.
import Check
import Core
import KernelFoundation

final class ExecParts {
    var threads: [UInt64: UnsafeMutablePointer<ThreadCore<CheckedWorld>>] = [:]
    var timers: [UInt64: UnsafeMutablePointer<TimerNode<CheckedWorld>>] = [:]
    var cpus: [UnsafeMutablePointer<CpuExec<CheckedWorld>>] = []
    var lending: UnsafeMutablePointer<Lending<CheckedWorld>>?
    /// By CPU: when its timer fires. All ones: off.
    var deadlines: [Ghost] = []
    var clock: Ghost?
    var random: [UInt64] = []
    var onExit: (ThreadRef) -> Void = { _ in }
    var onFire: (TimerRef) -> Void = { _ in }

    /// See `Model.atDrop`.
    func drop() {
        for thread in threads.values {
            thread.deinitialize(count: 1)
            thread.deallocate()
        }
        for timer in timers.values {
            timer.deinitialize(count: 1)
            timer.deallocate()
        }
        for cpu in cpus {
            cpu.deinitialize(count: 1)
            cpu.deallocate()
        }
        lending?.deinitialize(count: 1)
        lending?.deallocate()
        (threads, timers, cpus, lending) = ([:], [:], [], nil)
        (deadlines, clock, random) = ([], nil, [])
        (onExit, onFire) = ({ _ in }, { _ in })
    }
}

extension CheckedWorld {
    /// Before anything else of this file. `random` are the numbers that `random()` may give,
    /// of which the model takes one at each call: none, and random preemption is off.
    public func makeExec(random: [UInt64] = [], exited: @escaping (ThreadRef) -> Void = { _ in },
                         fired: @escaping (TimerRef) -> Void = { _ in }) {
        let parts = ExecParts()
        exec = parts
        parts.clock = model.ghost()
        parts.random = random
        parts.onExit = exited
        parts.onFire = fired
        parts.lending = .allocate(capacity: 1)
        parts.lending!.initialize(to: Lending(self))
    }

    public static func ref(_ thread: Int) -> ThreadRef { ThreadRef(UInt64(thread + 1) * 2) }
    public static func number(_ thread: ThreadRef) -> Int { Int(thread.rawValue / 2) - 1 }

    /// A thread that runs when it is switched to, or as the first of a CPU.
    public func makeThread(_ name: String, priority: UInt8 = 120, boundTo cpu: Int? = nil,
                           mayRemain: (() -> Bool)? = nil, _ body: @escaping () -> Void) -> ThreadRef {
        let thread = Self.ref(model.stoppedThread(name, mayRemain: mayRemain, body))
        let place = UnsafeMutablePointer<ThreadCore<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: ThreadCore(self, priority: priority, boundTo: cpu))
        exec!.threads[thread.rawValue] = place
        return thread
    }

    @discardableResult
    public func makeCPU(first: ThreadRef) -> Int {
        let cpu = model.makeCPU(first: Self.number(first))
        let place = UnsafeMutablePointer<CpuExec<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: CpuExec(self))
        exec!.cpus.append(place)
        exec!.deadlines.append(model.ghost(.max))
        return cpu
    }

    public func makeTimer() -> TimerRef {
        let timer = TimerRef(UInt64(exec!.timers.count + 1) * 2)
        let place = UnsafeMutablePointer<TimerNode<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: TimerNode(self))
        exec!.timers[timer.rawValue] = place
        return timer
    }

    /// In a CPU's handler: false when its timer is off. Otherwise the time is at least what
    /// it was set to, and it is off.
    public func timerFires() -> Bool {
        let deadline = exec!.deadlines[model.currentCPU()]
        let at = deadline.load()
        guard at != .max else { return false }
        deadline.store(.max)
        exec!.clock!.store(max(exec!.clock!.load(), at))
        return true
    }
}

extension CheckedWorld: ExecWorld {
    public subscript(thread: ThreadRef) -> ThreadCore<CheckedWorld> {
        @_unsafeSelfDependentResult borrow { exec!.threads[thread.rawValue]!.pointee }
    }
    public subscript(timer: TimerRef) -> TimerNode<CheckedWorld> {
        @_unsafeSelfDependentResult borrow { timerPlace(timer).pointee }
    }
    public subscript(cpu cpu: Int) -> CpuExec<CheckedWorld> {
        @_unsafeSelfDependentResult borrow { exec!.cpus[cpu].pointee }
    }
    public var lending: Lending<CheckedWorld> { @_unsafeSelfDependentResult borrow { exec!.lending!.pointee } }

    /// A thread's timer is the first of its fields.
    private func timerPlace(_ timer: TimerRef) -> UnsafeMutablePointer<TimerNode<CheckedWorld>> {
        guard let thread = timer.thread else { return exec!.timers[timer.rawValue]! }
        return UnsafeMutableRawPointer(exec!.threads[thread.rawValue]!).assumingMemoryBound(to: TimerNode<CheckedWorld>.self)
    }

    public var cpuCount: Int { exec!.cpus.count }

    public func withLock<C: Context & ~Copyable, R>(
        _ lock: borrowing Lock, _ context: inout C, thenMasked next: (R, inout Masked) -> Void,
        _ body: (inout Spinning) -> R) -> R {
        let wereOn = model.disableInterrupts()
        let result = withLock(lock, &context, body)
        masked { next(result, &$0) }
        model.restoreInterrupts(wereOn)
        return result
    }

    public func currentThread() -> ThreadRef { Self.ref(model.currentThread()) }

    public func switchTo(_ next: ThreadRef, _ context: inout Masked) -> ThreadRef {
        Self.ref(model.switchTo(Self.number(next)))
    }

    public func now() -> UInt64 { exec!.clock!.load() }
    /// A timer that is set fires at any moment from then on: an interrupt to this CPU, which
    /// must have a handler, is pending, and the search chooses when it is taken.
    public func setTimer(at: UInt64?) {
        let cpu = model.currentCPU()
        exec!.deadlines[cpu].store(at ?? .max)
        if at != nil { model.sendInterrupt(toCPU: cpu) }
    }

    public func idleWait(_ context: inout Masked) {
        model.idleWait()
        model.disableInterrupts()
    }

    public func random() -> UInt64? {
        let numbers = exec!.random
        return numbers.isEmpty ? nil : numbers[model.choose(numbers.count)]
    }

    public func exited(_ thread: ThreadRef, _ context: inout Masked) { exec!.onExit(thread) }
    public func fire(_ timer: TimerRef, _ context: inout InInterrupt) { exec!.onFire(timer) }
}
