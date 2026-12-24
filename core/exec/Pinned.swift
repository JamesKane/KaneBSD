// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Runs `body` with the thread kept on its CPU, and not preempted. Interrupts stay as they
/// are. It holds the caller's context, so `body` cannot sleep.
@inline(__always) public func withPinned<C: Context & ~Copyable, R: ~Copyable, E: Error>(
    _ context: inout C, _ body: (inout Pinned) throws(E) -> R
) throws(E) -> R {
    // Sound: there is no scheduler yet, so nothing moves or preempts. It will count here.
    var pinned = unsafe Pinned()
    return try body(&pinned)
}
