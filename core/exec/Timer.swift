// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import CFoundation
import Synchronization
#endif
import KernelFoundation

// Timers (docs/lld/threads.md, Time). Each CPU has its armed ones in a heap, and its
// hardware is set for the first of them, or for the end of the time slice. A timer has a
// home, the CPU it was made on: that CPU's lock guards its node, always. A thread's own
// timer is apart: only the thread arms and removes it, and its home is where it last did.

/// Names the code of a timer, and the type of the object that the code works on.
public protocol TimerBody {
    associatedtype Object: Counted & ~Copyable
    static func fire(_ object: borrowing Object, _ context: inout InInterrupt)
}

/// `TimerNode.phase`. Idle and armed are told apart by `isArmed`.
enum TimerPhase: UInt64 {
    case idle
    case firing
    /// Firing, and to be armed at `deadline` when `fire` has returned.
    case armedAgain
    /// `stop` waits for `fire` to return, or has not yet seen that it did. `arm` is refused.
    case stopping
}

/// In `TimerNode.home`, beside the CPU: `fire` is running. It is in that word because
/// `stop` waits on it without the lock.
var timerIsFiring: UInt64 { 1 << 32 }

extension Exec {
    /// A node that is in no heap, to be a timer of this home.
    public func setHome(_ timer: TimerRef, _ cpu: Int) {
        world[timer].home.store(CpuField.of(cpu), .relaxed)
    }

    /// The CPU whose lock guards the node. It does not change for a timer that is no thread's.
    private func home(_ timer: TimerRef) -> Int {
        CpuField.cpu(world[timer].home.load(.relaxed) & (timerIsFiring - 1))!
    }

    /// Arms it, or moves it, for the counter's value `deadline`. False when `stop` is under
    /// way, which refuses.
    @discardableResult
    public func arm(_ timer: TimerRef, at deadline: UInt64, _ context: inout some Context & ~Copyable) -> Bool {
        let home = home(timer)
        return world.masked { masked in
            // Never in the past: else a `fire` that arms for now would be called again and
            // again by the one pass of `fireDue`, which would not end.
            let at = max(deadline, world.now() &+ 1)
            var isFirstChanged = false
            let isAccepted = world.withLock(world[cpu: home].timers.lock, &masked) { _ in
                switch TimerPhase(rawValue: world[timer].phase.load())! {
                case .stopping:
                    return false
                case .firing, .armedAgain:
                    world[timer].phase.store(TimerPhase.armedAgain.rawValue)
                    world[timer].deadline.store(at)
                case .idle:
                    let before = world[cpu: home].timers.firstDeadline(world)
                    if world[timer].isArmed.load() != 0 { world[cpu: home].timers.remove(world, timer) }
                    world[cpu: home].timers.insert(world, timer, at: at)
                    isFirstChanged = world[cpu: home].timers.firstDeadline(world) != before
                }
                return true
            }
            if isFirstChanged {
                if world.cpu(&masked) == home {
                    setHardwareTimer(&masked)
                } else {
                    world.interrupt(home, .timers)
                }
            }
            return isAccepted
        }
    }

    /// One try to make it idle. False while `fire` is running: the caller waits for
    /// `timerIsFiring` to go, and tries again. Meanwhile `arm` is refused.
    func tryStop(_ timer: TimerRef, _ context: inout some Context & ~Copyable) -> Bool {
        let home = home(timer)
        return world.masked { masked in
            var wasRemoved = false
            let isStopped = world.withLock(world[cpu: home].timers.lock, &masked) { _ in
                if world[timer].home.load(.relaxed) & timerIsFiring != 0 {
                    world[timer].phase.store(TimerPhase.stopping.rawValue)
                    return false
                }
                if world[timer].isArmed.load() != 0 {
                    world[cpu: home].timers.remove(world, timer)
                    wasRemoved = true
                }
                world[timer].phase.store(TimerPhase.idle.rawValue)
                return true
            }
            // Another CPU's hardware is left as it is: it interrupts once for nothing.
            if wasRemoved, world.cpu(&masked) == home { setHardwareTimer(&masked) }
            return isStopped
        }
    }

    /// When it returns, the timer is idle and `fire` is not running.
    public func stop(_ timer: TimerRef, _ context: inout Sleepable) {
        // It may spin: the caller holds no spin lock, and `fire` runs to its end with
        // interrupts masked, on another CPU.
        while !tryStop(timer, &context) {
            world.wait(world[timer].home, until: { $0 & timerIsFiring == 0 })
        }
    }

    /// Whether the node may end.
    public func isIdle(_ timer: TimerRef) -> Bool {
        let home = home(timer)
        return world.masked { masked in
            world.withLock(world[cpu: home].timers.lock, &masked) { _ in
                world[timer].isArmed.load() == 0 && world[timer].phase.load() == TimerPhase.idle.rawValue
                    && world[timer].home.load(.relaxed) & timerIsFiring == 0
            }
        }
    }

    // MARK: When the deadline comes

    /// What `takeDue` found: a timer whose `fire` is to be called, or a thread's, which is
    /// done with.
    enum Due { case nothing, thread, fire(TimerRef) }

    /// Takes one timer whose time has come out of this CPU's heap.
    func takeDue(now: UInt64, _ context: inout InInterrupt) -> Due {
        let cpu = world.cpu(&context)
        return world.withLock(world[cpu: cpu].timers.lock, &context) { spinning in
            guard let due = world[cpu: cpu].timers.takeDue(world, now: now) else { return Due.nothing }
            if let thread = due.thread {
                timeOut(thread, &spinning)
                return .thread
            }
            world[due].phase.store(TimerPhase.firing.rawValue)
            world[due].home.store(CpuField.of(cpu) | timerIsFiring, .relaxed)
            return .fire(due)
        }
    }

    /// `fire` has returned.
    func endFiring(_ timer: TimerRef, _ context: inout InInterrupt) {
        let cpu = world.cpu(&context)
        world.withLock(world[cpu: cpu].timers.lock, &context) { _ in
            switch TimerPhase(rawValue: world[timer].phase.load())! {
            case .armedAgain:
                world[timer].phase.store(TimerPhase.idle.rawValue)
                world[cpu: cpu].timers.insert(world, timer, at: world[timer].deadline.load())
            case .firing:
                world[timer].phase.store(TimerPhase.idle.rawValue)
            case .stopping, .idle:
                break
            }
            // Releasing: pairs with the acquiring wait in `stop`, whose caller then sees
            // what `fire` wrote.
            world[timer].home.store(CpuField.of(cpu), .releasing)
        }
    }

    /// Calls all this CPU's timers that are due at `now`, then ends the time slice if its
    /// time is over, and sets the hardware for what comes next.
    public func fireDue(now: UInt64, _ context: inout InInterrupt) {
        pass: while true {
            switch takeDue(now: now, &context) {
            case .nothing:
                break pass
            case .thread:
                continue
            case .fire(let timer):
                world.fire(timer, &context)
                endFiring(timer, &context)
            }
        }
        endSlice(now: now, &context)
        setHardwareTimer(&context)
    }

    /// To the earlier of the first timer and the slice's end. The caller holds no run
    /// queue's and no timers' lock.
    public func setHardwareTimer(_ context: inout some StaysPut & ~Copyable) {
        // Masked from the look to the setting: else an interrupt in between, which sets the
        // hardware for something sooner, would be undone.
        world.masked { masked in
            let cpu = world.cpu(&masked)
            var next = world.withLock(world[cpu: cpu].timers.lock, &masked) { _ in
                world[cpu: cpu].timers.firstDeadline(world) ?? .max
            }
            let slice = world.withLock(world[cpu: cpu].queue.lock, &masked) { _ in world[cpu: cpu].queue.sliceEnd.load() }
            // A slice that is over, with the switch already asked for, needs no interrupt.
            // While the thread is pinned it would get one after each instruction.
            if slice > world.now() || world[cpu: cpu].needsReschedule.load(.relaxed) == 0 { next = min(next, slice) }
            world.setTimer(at: next == .max ? nil : next)
        }
    }

    // MARK: A thread's own

    /// Of the current thread, on this CPU, under the object's lock.
    public func armOwnTimer(at deadline: UInt64, _ context: inout Spinning) {
        let timer = TimerRef(of: world.currentThread())
        let cpu = world.cpu(&context)
        world.withLock(world[cpu: cpu].timers.lock, &context) { _ in
            setHome(timer, cpu)
            world[cpu: cpu].timers.insert(world, timer, at: deadline)
        }
        setHardwareTimer(&context)
    }

    /// Of the current thread, from whichever CPU's heap has it, if one still has. When it
    /// returns, `timeOut` is not running for it and will not.
    public func removeOwnTimer(_ context: inout some Context & ~Copyable) {
        let timer = TimerRef(of: world.currentThread())
        // Only this thread writes it. None: it never had a deadline.
        guard let home = CpuField.cpu(world[timer].home.load(.relaxed)) else { return }
        world.masked { masked in
            let wasRemoved = world.withLock(world[cpu: home].timers.lock, &masked) { _ in
                guard world[timer].isArmed.load() != 0 else { return false }
                world[cpu: home].timers.remove(world, timer)
                return true
            }
            if wasRemoved, world.cpu(&masked) == home { setHardwareTimer(&masked) }
        }
    }
}

#if hasFeature(Embedded)
// MARK: The kernel's timers

/// What a `Timer` keeps in memory of its own, so that the value may move.
private struct KernelTimer: ~Copyable {
    /// First: a `TimerRef` is its address, and so the address of this.
    let node: TimerNode<KernelWorld>
    let function: @convention(thin) (UInt, inout InInterrupt) -> Void
    /// The object's address, stored by `arm`.
    let object: Atomic<UInt>
}

/// A timer of a fixed code, `Body`: a field of the object that the code works on.
@safe public struct Timer<Body: TimerBody>: ~Copyable, @unchecked Sendable {
    private let node: UnsafeMutablePointer<KernelTimer>
    /// Gives this value an address, by which `arm` knows whose field it is.
    private let place = Atomic<UInt8>(0)

    private var ref: TimerRef {
        // Sound: only the address.
        TimerRef(UInt64(UInt(bitPattern: unsafe node)))
    }

    private struct Thick { let run: (UInt, inout InInterrupt) -> Void }

    /// `Body.fire` as a thin function. Swift 6.4.4 cannot refer to generic code as one
    /// ("nontrivial thin function reference"), and a call of a stored thick one is counted.
    /// Once specialised, a closure that captures nothing but `Body` is its code's address
    /// and a null context, which its code does not look at. QEMU's tests call it.
    private static func thunk() -> @convention(thin) (UInt, inout InInterrupt) -> Void {
        let thick = Thick { object, context in
            // Sound: `arm` stored the address of an Object, which is there until its timer
            // is stopped (see `arm`).
            unsafe Body.fire(UnsafePointer<Body.Object>(bitPattern: object)!.pointee, &context)
        }
        return withUnsafeBytes(of: thick) { words in
            // Sound: the context is the second word.
            precondition(unsafe words.load(fromByteOffset: 8, as: UInt.self) == 0, "a thick function has a context")
            // Sound: the first word is code of this signature, which needs no context.
            return unsafe words.load(as: (@convention(thin) (UInt, inout InInterrupt) -> Void).self)
        }
    }

    /// Its home is this CPU. `ENXIO` before CPU 0 has its timers.
    public init() throws(Errno) {
        let world = KernelWorld()
        let count = world.cpuCount
        guard count > 0 else { throw .ENXIO }
        // Sound: new memory, large enough, which `deinit` gives back.
        guard let memory = unsafe memory_allocate(MemoryLayout<KernelTimer>.size, MemoryLayout<KernelTimer>.alignment)
        else { throw .ENOMEM }
        // Sound: the same.
        unsafe node = memory.bindMemory(to: KernelTimer.self, capacity: 1)
        // Sound: the same, and nobody else has it yet.
        unsafe node.initialize(to: KernelTimer(node: TimerNode(world), function: Self.thunk(), object: Atomic(0)))
        let cpu = world.cpuHint()
        Exec(world).setHome(ref, cpu < count ? cpu : 0)
    }

    /// `object` is the one that this timer is a field of, or this panics: no reference is
    /// counted, and only a field cannot outlive its object. It must be stopped before the
    /// object ends. While `stop` is under way this does nothing.
    public borrowing func arm(at instant: Instant, for object: borrowing Ref<Body.Object>,
                              _ context: inout some Context & ~Copyable) {
        let offset = withUnsafePointer(to: place) { UInt(bitPattern: $0) } &- object.address
        precondition(offset < UInt(MemoryLayout<Body.Object>.size), "a timer is armed for an object that it is no field of")
        // Sound: the node is there as long as this value. Relaxed: the lock that `arm` takes
        // is what shows it to the CPU that calls `fire`.
        unsafe node.pointee.object.store(object.address, ordering: .relaxed)
        Exec(KernelWorld()).arm(ref, at: counterClock.counter(notBefore: instant), &context)
    }

    /// As `arm`, for the object of the last `arm`: what a `fire` uses, which has no `Ref`.
    public borrowing func armAgain(at instant: Instant, _ context: inout some Context & ~Copyable) {
        // Sound: only looked at. The object is that of this timer, which the caller borrows.
        precondition(unsafe node.pointee.object.load(ordering: .relaxed) != 0, "a timer is armed again that never was")
        Exec(KernelWorld()).arm(ref, at: counterClock.counter(notBefore: instant), &context)
    }

    /// When it returns, the timer is not armed, and `fire` is not running.
    public borrowing func stop(_ context: inout Sleepable) {
        Exec(KernelWorld()).stop(ref, &context)
    }

    deinit {
        if !Exec(KernelWorld()).isIdle(ref) { panic("a timer is dropped while armed or firing") }
        // Sound: idle, so in no heap, and nobody else has the address.
        unsafe node.deinitialize(count: 1)
        unsafe memory_free(node, MemoryLayout<KernelTimer>.size, MemoryLayout<KernelTimer>.alignment)
    }
}

/// Before the first `Timer` and the first deadline: CPU 0's queue and heap, if the
/// scheduler has not made them.
public func startTimers() throws(Errno) {
    if KernelWorld().cpuCount == 0 { try addCpuExec() }
}

/// `fire` of a timer that is no thread's: `TimerRef` is the address of its node.
func fireKernelTimer(_ timer: TimerRef, _ context: inout InInterrupt) {
    // Sound: the timer is firing, so `stop` has not returned and its memory is there.
    let node = unsafe UnsafePointer<KernelTimer>(bitPattern: UInt(timer.rawValue))!
    // Sound: the same. Relaxed: `takeDue` took the lock under which it was stored.
    unsafe node.pointee.function(node.pointee.object.load(ordering: .relaxed), &context)
}
#endif
