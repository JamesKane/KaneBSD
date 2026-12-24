// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// A lock that owns the value it guards. Waiting for it does not sleep.
///
/// Interrupts are masked while it is held, as with FreeBSD's spin mutexes, so an interrupt
/// handler may take it too.
@safe public struct SpinLock<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let isTaken: Atomic<UInt32>
    private let cell: Cell<Value>

    public init(_ value: consuming Value) {
        isTaken = Atomic(0)
        cell = Cell(value)
    }

    /// Runs `body` with the value, and with a context that can take further spin locks.
    public borrowing func withLock<C: Context & ~Copyable, R: ~Copyable, E: Error>(
        _ context: inout C, _ body: (inout Value, inout Spinning) throws(E) -> R
    ) throws(E) -> R {
        let interrupts = interrupts_mask()
        // Acquiring: sees everything the last holder wrote before its release below.
        while isTaken.exchange(1, ordering: .acquiring) != 0 {
            // Relaxed: only a hint that another exchange is worth trying.
            while isTaken.load(ordering: .relaxed) != 0 { processor_pause() }
        }
        defer {
            // Releasing: pairs with the exchange above.
            isTaken.store(0, ordering: .releasing)
            interrupts_restore(interrupts)
        }
        // Sound: this is code inside a spin lock.
        var spinning = unsafe Spinning()
        // Sound: the lock is held, so this is the only access.
        return try unsafe cell.withValue { (value) throws(E) -> R in try body(&value, &spinning) }
    }
}
