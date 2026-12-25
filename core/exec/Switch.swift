// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Switching, waking, the run queue and priorities (docs/lld/threads.md, Switching, Sleeping
// and waking, Changing a priority). No two run-queue locks are ever held together.

/// Why a CPU should look again: bits of `needsReschedule`, which only that CPU writes, with
/// interrupts masked.
enum Asked {
    /// A better thread is ready.
    static var preempt: UInt64 { 1 }
    /// The running thread's time is over.
    static var slice: UInt64 { 2 }
    /// The hardware timer is to be set anew, by whoever holds no lock.
    static var timer: UInt64 { 4 }
}

extension Exec {
    /// Looks for the thread that this CPU should run, and switches to it. No spin lock is held.
    public func reschedule(_ why: SwitchReason, _ context: inout Masked) {
        let cpu = world.cpu(&context)
        let current = world.currentThread()
        let idle = ThreadRef(world[cpu: cpu].idleThread.load(.relaxed))
        var next = ThreadRef.none
        world.withLock(world[cpu: cpu].queue.lock, &context) { _ in
            world[cpu: cpu].needsReschedule.store(0, .relaxed)
            if (why == .preempted || why == .yield) && current != idle {
                // A preempted thread keeps the rest of its time. With a new slice each time, a
                // better thread that wakes often would keep this one's equals waiting for ever.
                let end = world[cpu: cpu].queue.sliceEnd.load(), now = world.now()
                let hasTime = why == .preempted && end > now
                world[current].sliceLeft.store(hasTime && end != .max ? end - now : 0)
                enqueue(current, on: cpu, first: hasTime)
            }
            next = takeNext(cpu) ?? idle
            precondition(next != .none, "no idle thread")
            // Acquiring: a thread that is not this CPU's own has left its old one, and its
            // stack pointer is saved.
            let on = world[next].onCpu.load(.acquiring)
            precondition(on == CpuField.none || on == CpuField.of(cpu), "a thread that runs elsewhere")
            // Sequentially consistent, with the thread's load of `attention` on its way out,
            // and a poster's store of that and load of this: see `post`.
            world[next].onCpu.store(CpuField.of(cpu), .sequentiallyConsistent)
            world[next].lastCpu.store(CpuField.of(cpu), .relaxed)
            world[next].state.store(ThreadState.running.rawValue, .relaxed)
            // Sequentially consistent, after `queuedOn`: see `setPriority`.
            let priority = next == idle ? RunQueue<W>.idlePriority : world[next].priority.load(.sequentiallyConsistent)
            world[cpu: cpu].queue.runningPriority.store(priority)
            let slice = next == idle ? nil : world[cpu: cpu].queue.slice(world, running: priority)
            let left = world[next].sliceLeft.load()
            world[next].sliceLeft.store(0)
            world[cpu: cpu].queue.sliceEnd.store(slice.map { world.now() &+ (left == 0 ? $0 : min(left, $0)) } ?? .max)
            // Sequentially consistent: wakers and `finishSwitch` look for idle CPUs.
            world[cpu: cpu].isIdle.store(next == idle ? 1 : 0, .sequentiallyConsistent)
        }
        // Not under the queue's lock: the timers' comes before it.
        setHardwareTimer(&context)
        if next == current { return }
        if why == .exit { world[cpu: cpu].queue.leftIsDead.store(1) }
        // Perhaps on another CPU afterwards, so `cpu` is not used below.
        let left = world.switchTo(next, &context)
        finishSwitch(left, &context)
    }

    /// The other side of a switch, on the new stack. `left` is the thread that was left.
    public func finishSwitch(_ left: ThreadRef, _ context: inout Masked) {
        let cpu = world.cpu(&context)
        let isDead = world[cpu: cpu].queue.leftIsDead.load() != 0
        if isDead { world[cpu: cpu].queue.leftIsDead.store(0) }
        // Releasing: the saved stack pointer and the stack, for whoever reads `onCpu`
        // acquiring and runs it. Sequentially consistent, with the load of the count below:
        // a waker stores the count and then loads `onCpu`, so one of the two sees that the
        // thread may move. QEMU does not check this. Nothing of `left` is used after it, since
        // it may run and end elsewhere. One that has ended cannot: the reaper frees it, and
        // gets it from `exited`.
        world[left].onCpu.store(CpuField.none, .sequentiallyConsistent)
        if isDead { world.exited(left, &context) }
        if world[cpu: cpu].queue.count.load(.sequentiallyConsistent) != 0, let other = idleCpu(except: cpu) {
            world.interrupt(other, .reschedule)
        }
    }

    /// Puts a thread into a run queue. The caller has woken it, or just made it, so nobody
    /// else does this.
    public func makeReady(_ thread: ThreadRef, _ context: inout Spinning) {
        let here = world.cpu(&context)
        // Acquiring at least. Sequentially consistent for the same reason as `finishSwitch`.
        // While it is set, only that CPU may pick the thread.
        let target = CpuField.cpu(world[thread].onCpu.load(.sequentiallyConsistent)) ?? place(thread, here: here)
        world.withLock(world[cpu: target].queue.lock, &context) { _ in
            enqueue(thread, on: target, first: false)
            let wasBusy = world[cpu: target].queue.runningPriority.load() != RunQueue<W>.idlePriority
            compare(thread, queuedOn: target, here: here)
            if wasBusy && world[thread].boundTo.load(.relaxed) == CpuField.none
                && world[thread].onCpu.load(.sequentiallyConsistent) == CpuField.none, let other = idleCpu(except: target) {
                world.interrupt(other, .reschedule)
            }
        }
    }

    /// Under the lending lock. Moves the thread in its queue, and compares it with what runs.
    public func setPriority(_ thread: ThreadRef, to priority: UInt64, _ context: inout Spinning) {
        let here = world.cpu(&context)
        // This store and load, and those of `enqueue`, are sequentially consistent: either
        // the inserter sees the new priority, or this sees the queue.
        world[thread].priority.store(priority, .sequentiallyConsistent)
        var isDone = false
        while !isDone {
            let queued = world[thread].queuedOn.load(.sequentiallyConsistent)
            guard let cpu = CpuField.cpu(queued) else { break }
            world.withLock(world[cpu: cpu].queue.lock, &context) { _ in
                // It was picked, or moved, meanwhile.
                if world[thread].queuedOn.load(.relaxed) != queued { return }
                isDone = true
                if world[thread].queuedPriority.load() == priority { return }
                world[cpu: cpu].queue.move(world, thread, from: world[thread].queuedPriority.load(), to: priority)
                world[thread].queuedPriority.store(priority)
                compare(thread, queuedOn: cpu, here: here)
            }
        }
        if thread != world.currentThread() { return }
        world.withLock(world[cpu: here].queue.lock, &context) { _ in
            world[cpu: here].queue.runningPriority.store(priority)
            guard let best = world[cpu: here].queue.bestPriority() else { return }
            // One that is better now, or that is equal and needs a slice.
            if world[cpu: here].queue.shouldPreempt(running: priority, by: best) {
                ask(Asked.preempt, of: here, here: here)
            } else if best >> 2 == priority >> 2 && world[cpu: here].queue.sliceEnd.load() == .max {
                world[cpu: here].queue.sliceEnd.store(world.now() &+ world[cpu: here].queue.sliceLength.load())
                ask(Asked.timer, of: here, here: here)
            }
        }
    }

    /// Ends the wait of which `word` was read from `thread`'s `wait`, unless it has ended.
    /// True when the caller has woken the thread, which it then makes ready.
    func endWait(_ thread: ThreadRef, _ word: UInt64, as state: WaitState) -> Bool {
        // Relaxed: what matters reaches the sleeper through the run queue's lock, and, if it
        // asks again, through the object's. Until `makeReady` it cannot run.
        WaitState.state(word) == WaitState.waiting.rawValue
            && world[thread].wait.compareExchange(word, state.rawValue, .relaxed)
    }

    /// A thread's own timer went off. Under the lock of that CPU's timers.
    public func timeOut(_ thread: ThreadRef, _ context: inout Spinning) {
        // Relaxed: the thread armed the timer on this CPU after it stored the word.
        if endWait(thread, world[thread].wait.load(.relaxed), as: .timedOut) { makeReady(thread, &context) }
    }

    public func endSlice(now: UInt64, _ context: inout InInterrupt) {
        let cpu = world.cpu(&context)
        world.withLock(world[cpu: cpu].queue.lock, &context) { _ in
            if world[cpu: cpu].queue.sliceEnd.load() <= now {
                world[cpu: cpu].queue.sliceEnd.store(.max)
                ask(Asked.slice, of: cpu, here: cpu)
            }
        }
    }

    /// What another CPU's interrupt asks for.
    public func askedToReschedule<C: StaysPut & ~Copyable>(_ context: inout C) {
        let cpu = world.cpu(&context)
        world.masked { _ in ask(Asked.preempt, of: cpu, here: cpu) }
    }

    // MARK: The idle thread

    /// The body of a CPU's idle thread.
    public func idleLoop() -> Never {
        world.masked { masked in
            // Sequentially consistent: wakers look for CPUs that may be given threads.
            world[cpu: world.cpu(&masked)].isScheduling.store(1, .sequentiallyConsistent)
        }
        while true { world.masked { idleOnce(&$0) } }
    }

    /// Runs what there is, here or elsewhere, and else waits for an interrupt. Interrupts
    /// stay masked from the look to the wait, so a wake-up in between is not lost.
    func idleOnce(_ context: inout Masked) {
        reschedule(.yield, &context)
        let cpu = world.cpu(&context)
        // Between `isIdle`, stored above, and the looks at the queues: pairs with the
        // sequentially consistent stores of `onCpu` and of the counts, and their loads of
        // `isIdle`. QEMU does not check this.
        world.fence()
        // `finishSwitch` may have woken one here, without an interrupt.
        if world[cpu: cpu].queue.count.load(.sequentiallyConsistent) != 0
            || world[cpu: cpu].needsReschedule.load(.relaxed) != 0 { return }
        if takeFromOther(cpu, &context) { return }
        world.idleWait(&context)
    }

    /// Moves one thread from another CPU's queue to this one.
    private func takeFromOther(_ cpu: Int, _ context: inout Masked) -> Bool {
        var other = 0
        while other < world.cpuCount {
            if other != cpu && world[cpu: other].queue.count.load(.sequentiallyConsistent) != 0 {
                var taken = ThreadRef.none
                world.withLock(world[cpu: other].queue.lock, &context) { _ in
                    guard let thread = world[cpu: other].queue.takeForOther(world) else { return }
                    world[thread].queuedOn.store(CpuField.none, .sequentiallyConsistent)
                    taken = thread
                }
                if taken != .none {
                    world.withLock(world[cpu: cpu].queue.lock, &context) { _ in enqueue(taken, on: cpu, first: false) }
                    return true
                }
            }
            other += 1
        }
        return false
    }

    // MARK: Under a queue's lock, or choosing one

    private func enqueue(_ thread: ThreadRef, on cpu: Int, first: Bool) {
        precondition(world[thread].queuedOn.load(.relaxed) == CpuField.none, "a thread in two run queues")
        // See `setPriority`.
        world[thread].queuedOn.store(CpuField.of(cpu), .sequentiallyConsistent)
        let priority = world[thread].priority.load(.sequentiallyConsistent)
        world[thread].queuedPriority.store(priority)
        world[thread].state.store(ThreadState.ready.rawValue, .relaxed)
        world[cpu: cpu].queue.insert(world, thread, priority: priority, first: first)
    }

    private func takeNext(_ cpu: Int) -> ThreadRef? {
        let count = world[cpu: cpu].queue.count.load(.relaxed)
        if count == 0 { return nil }
        let taken: ThreadRef?
        if let random = world.random() {
            taken = world[cpu: cpu].queue.takeAt(world, Int(truncatingIfNeeded: random % count))
        } else {
            taken = world[cpu: cpu].queue.takeBest(world)
        }
        if let taken { world[taken].queuedOn.store(CpuField.none, .sequentiallyConsistent) }
        return taken
    }

    /// Whether a thread that was put into `cpu`'s queue should run there now, or gives what
    /// runs there a slice. Under that queue's lock.
    private func compare(_ thread: ThreadRef, queuedOn cpu: Int, here: Int) {
        let priority = world[thread].queuedPriority.load()
        let running = world[cpu: cpu].queue.runningPriority.load()
        if world[cpu: cpu].queue.shouldPreempt(running: running, by: priority) {
            ask(Asked.preempt, of: cpu, here: here)
        } else if priority >> 2 == running >> 2 && world[cpu: cpu].queue.sliceEnd.load() == .max {
            world[cpu: cpu].queue.sliceEnd.store(world.now() &+ world[cpu: cpu].queue.sliceLength.load())
            ask(Asked.timer, of: cpu, here: here)
        }
    }

    private func ask(_ what: UInt64, of cpu: Int, here: Int) {
        if cpu != here { return world.interrupt(cpu, what == Asked.timer ? .timers : .reschedule) }
        let asked = world[cpu: cpu].needsReschedule.load(.relaxed)
        world[cpu: cpu].needsReschedule.store(asked | what, .relaxed)
    }

    private func mayBeGiven(_ cpu: Int) -> Bool { world[cpu: cpu].isScheduling.load(.sequentiallyConsistent) != 0 }

    private func isIdle(_ cpu: Int) -> Bool {
        mayBeGiven(cpu) && world[cpu: cpu].isIdle.load(.sequentiallyConsistent) != 0
    }

    private func idleCpu(except not: Int) -> Int? {
        var cpu = 0
        while cpu < world.cpuCount {
            if cpu != not && isIdle(cpu) { return cpu }
            cpu += 1
        }
        return nil
    }

    /// The CPU it is bound to; or the last if it is idle, else an idle one, else the last.
    private func place(_ thread: ThreadRef, here: Int) -> Int {
        if let bound = CpuField.cpu(world[thread].boundTo.load(.relaxed)) { return bound }
        let last = CpuField.cpu(world[thread].lastCpu.load(.relaxed))
        if let last, isIdle(last) { return last }
        if let idle = idleCpu(except: -1) { return idle }
        if let last, mayBeGiven(last) { return last }
        return here
    }
}
