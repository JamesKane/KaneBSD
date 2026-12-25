// SPDX-License-Identifier: BSD-2-Clause
//
// For a world that models more than memory, such as a TLB or a controller of interrupts:
// state of its own, what a table walker may read, a step of its own, and a choice.

/// A word of the model's surroundings, outside the memory model: every thread sees the
/// newest value at once, using it is no step, and it races with nothing. It is part of the
/// state, which a variable that threads share is not.
public struct Ghost {
    unowned let model: Model
    let index: Int

    public func load() -> UInt64 {
        let value = model.ghosts[index]
        model.observe(value)
        return value
    }

    public func store(_ value: UInt64) { model.ghosts[index] = value }

    /// For the final check, and for a world's own checks: what a thread is not told.
    public var value: UInt64 { model.ghosts[index] }
}

extension Model {
    /// Ends this execution here, without a failure: the model does not follow it further. So
    /// the model is bounded by that, and says by what. From a thread or handler, which does
    /// not go on. What the cut-off part held is not looked at.
    public func prune() {
        isPruned = true
        step("pruned")
    }
}

extension Atomic {
    /// What a table walker of that CPU may read here now: a value that is at or after what
    /// the CPU has seen, and after what a seq_cst fence or store has published to all.
    /// It is no step, and it changes no view.
    public func walkable(onCPU cpu: Int) -> [Value] {
        let core = model.cores[cpu]
        let seen = core.observers[core.inHandler ? 1 : 0].current.seen[cell]
        let values = model.cells[cell][Int(max(seen, model.sequential[cell]))...].map(\.value)
        for value in values { model.observe(value) }
        return values.map { Value(truncatingIfNeeded: $0) }
    }
}

extension Model {
    public func ghost(_ initial: UInt64 = 0) -> Ghost {
        precondition(!started, "ghosts are made in the setup closure")
        ghosts.append(initial)
        return Ghost(model: self, index: ghosts.count - 1)
    }

    /// Does nothing to memory. Others may run before it, and an interrupt may come, so what
    /// the caller does next happens at this point. `what` is for the trace.
    public func step(_ what: String) { _ = submit(.step(what)) }

    /// A number below `count`: the search takes each.
    public func choose(_ count: Int) -> Int {
        precondition(count > 0, "no choice")
        return Int(submit(.choose(count)))
    }

    /// Puts what a thread was told into its history, which is part of the state.
    func observe(_ value: UInt64) {
        if running >= 0 { fibers[running].observe(0x6768_6f73_7400_0000 &+ value) }
    }
}
