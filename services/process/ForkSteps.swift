// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The parts of `fork` and `vfork` that race (docs/lld/process-lifecycle.md, Fork), written
// against a world, so that the model checker runs these steps. The kernel's are in
// Fork.swift.

/// What fork's step 2 does with its parent.
public protocol ForkHost: ~Copyable {
    /// `signalsNoted`, under the tree's lock.
    borrowing func noteSignals(_ context: inout Sleepable) -> UInt64
    /// Whether the running thread has a signal to act on. If so, its way back is asked to
    /// look again.
    borrowing func hasSignalToActOn(_ context: inout Sleepable) -> Bool

    // A requirement, so that a model can plant a bug in it. The default is `noteFirst`.
    borrowing func noteThenLook(_ context: inout Sleepable) -> UInt64?
}

extension ForkHost where Self: ~Copyable {
    public borrowing func noteThenLook(_ context: inout Sleepable) -> UInt64? { noteFirst(&context) }

    /// **First the count is noted, then signals are looked for.** A signal that the look
    /// misses was sent after the note, so the count has changed by the time of the commit.
    /// Nil with one to act on: fork restarts.
    public borrowing func noteFirst(_ context: inout Sleepable) -> UInt64? {
        let noted = noteSignals(&context)
        if hasSignalToActOn(&context) { return nil }
        return noted
    }
}

extension ThreadHost where Self: ~Copyable {
    /// The wait of `vfork`'s parent, which is parked meanwhile: it counts as at the boundary
    /// and as stopped. `released` waits until the child has given the memory back, and no
    /// signal ends that. False from it, or from the wait to go on: the thread's end came, and
    /// it goes to the way back still parked.
    public borrowing func waitAsVforkParent(
        _ context: inout Sleepable, released: (inout Sleepable) -> Bool
    ) {
        park(&context)
        if !released(&context) { return }
        _ = unpark(&context)
    }
}
