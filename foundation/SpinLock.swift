// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// A lock that owns the value it guards. Waiting for it does not sleep.
///
/// Interrupts are masked while it is held, as with FreeBSD's spin mutexes, so an interrupt
/// handler may take it too.
@safe public struct SpinLock<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let word: LockWord
    private let cell: Cell<Value>

    public init(_ value: consuming Value) {
        word = LockWord()
        cell = Cell(value)
    }

    /// Runs `body` with the value, and with a context that can take further spin locks.
    public borrowing func withLock<C: Context & ~Copyable, R: ~Copyable, E: Error>(
        _ context: inout C, _ body: (inout Value, inout Spinning) throws(E) -> R
    ) throws(E) -> R {
        let interrupts = interrupts_mask()
        word.take()
        defer {
            word.give()
            interrupts_restore(interrupts)
        }
        // Sound: this is code inside a spin lock.
        var spinning = unsafe Spinning()
        // Sound: the lock is held, so this is the only access.
        return try unsafe cell.withValue { (value) throws(E) -> R in try body(&value, &spinning) }
    }
}

/// The word of a spin lock. It does not mask interrupts: whoever takes it has done that.
/// A global one is plain data, so the console can use it where a `SpinLock`, which holds a
/// value, would be made at its first use.
struct LockWord: ~Copyable {
    private let isTaken: Atomic<UInt32>

    /// Always inlined: only then is a global one plain data.
    @inline(__always) init() { isTaken = Atomic(0) }

    @inline(__always) func take() {
        while !tryTake() {
            // Relaxed: only a hint that another exchange is worth trying.
            while isTaken.load(ordering: .relaxed) != 0 { processor_pause() }
        }
    }

    /// Takes the lock when it is free, without waiting.
    @inline(__always) func tryTake() -> Bool {
        // Acquiring: sees everything the last holder wrote before it gave the lock back.
        isTaken.exchange(1, ordering: .acquiring) == 0
    }

    @inline(__always) func give() {
        // Releasing: pairs with the exchange above.
        isTaken.store(0, ordering: .releasing)
    }
}
