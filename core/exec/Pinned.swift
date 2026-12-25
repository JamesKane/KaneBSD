// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import CFoundation
#endif
import KernelFoundation

// Keeping a thread on its CPU, and when it is preempted (docs/lld/threads.md, Preemption).

extension Exec {
    /// The thread is not preempted until `unpin`. Before there are threads, nothing.
    public func pin() {
        let current = world.currentThread()
        if current == .none { return }
        // Only the thread and its CPU's handlers use the word. Sequentially consistent, so
        // that the compiler moves nothing of what is pinned before it.
        _ = world[current].pinCount.add(1, .sequentiallyConsistent)
    }

    /// Takes over what was asked meanwhile, unless interrupts are masked: whoever turns
    /// them on does it then.
    public func unpin() {
        let current = world.currentThread()
        if current == .none { return }
        // As in `pin`, for what comes after.
        if world[current].pinCount.subtract(1, .sequentiallyConsistent) != 1 { return }
        #if hasFeature(Embedded)
        if interrupts_masked() { return }
        #endif
        preemptIfAsked(drawing: false)
    }

    /// Interrupts are on, and no spin lock is held. A release that turned them on draws for
    /// random preemption.
    public func preemptIfAsked(drawing: Bool = true) {
        let current = world.currentThread()
        if current == .none { return }
        var draws = drawing
        while true {
            // The CPU may be another by the next line; then this thread was just switched, and
            // what is read here is checked again below.
            let hint = world.cpuHint()
            // The idle thread looks for itself.
            if world[cpu: hint].idleThread.load(.relaxed) == current.rawValue { return }
            let asked = world[cpu: hint].needsReschedule.load(.relaxed)
            let isPinned = world[current].pinCount.load(.relaxed) != 0
            let yields = draws && !isPinned && drawsYield()
            draws = false
            if asked & Asked.timer == 0 && !yields && (isPinned || asked == 0) { return }
            // Pinned at the end of the masked section, which turns interrupts on and so comes
            // here again: what is asked meanwhile is for the next round, not for a deeper call.
            pin()
            world.masked { masked in
                unpin(masked: &masked)
                take(yields: yields, &masked)
                pin()
            }
            _ = world[current].pinCount.subtract(1, .sequentiallyConsistent)
        }
    }

    /// As a trap returns to code that had interrupts on. They are masked.
    public func beforeReturn() {
        world.masked { masked in
            let current = world.currentThread()
            if current == .none || world[cpu: world.cpu(&masked)].idleThread.load(.relaxed) == current.rawValue { return }
            take(yields: world[current].pinCount.load(.relaxed) == 0 && drawsYield(), &masked)
        }
    }

    /// Whether the running thread may leave for its program now: nothing is asked of its CPU
    /// that is not done, and nothing of itself. Masked, and if true they stay masked until it
    /// has left: whoever asks later interrupts it there. Looking with interrupts on would miss
    /// an interrupt that came after the look. It may run other threads before it returns.
    public func mayLeave(_ context: inout Masked) -> Bool {
        let current = world.currentThread()
        precondition(world[current].pinCount.load(.relaxed) == 0, "a thread leaves for its program pinned")
        // The CPU may be another after each.
        while world[cpu: world.cpu(&context)].needsReschedule.load(.relaxed) != 0 { take(yields: false, &context) }
        return ownAttention() == .none
    }

    private func unpin(masked: inout Masked) {
        _ = world[world.currentThread()].pinCount.subtract(1, .sequentiallyConsistent)
    }

    /// Does what was asked of this CPU, as far as the thread may be preempted.
    private func take(yields: Bool, _ context: inout Masked) {
        let cpu = world.cpu(&context)
        var asked = world[cpu: cpu].needsReschedule.load(.relaxed)
        if asked & Asked.timer != 0 {
            asked &= ~Asked.timer
            world[cpu: cpu].needsReschedule.store(asked, .relaxed)
            setHardwareTimer(&context)
        }
        if world[world.currentThread()].pinCount.load(.relaxed) != 0 { return }
        if yields || asked & Asked.slice != 0 {
            reschedule(.yield, &context)
        } else if asked != 0 {
            reschedule(.preempted, &context)
        }
    }

    /// One in eight, when random preemption is on.
    private func drawsYield() -> Bool {
        if let random = world.random() { return random & 7 == 0 }
        return false
    }
}

#if hasFeature(Embedded)
/// Runs `body` with the thread kept on its CPU, and not preempted. Interrupts stay as they
/// are. It holds the caller's context, so `body` cannot sleep.
@inline(__always) public func withPinned<C: Context & ~Copyable, R: ~Copyable, E: Error>(
    _ context: inout C, _ body: (inout Pinned) throws(E) -> R
) throws(E) -> R {
    let exec = Exec(KernelWorld())
    exec.pin()
    defer { exec.unpin() }
    // Sound: the thread stays on this CPU until `unpin`.
    var pinned = unsafe Pinned()
    return try body(&pinned)
}
#endif
