// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// A lock that owns the value it guards. Waiting for it does not sleep.
///
/// Interrupts are masked while it is held, as with FreeBSD's spin mutexes, so an interrupt
/// handler may take it too.
@safe public struct SpinLock<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let word: LockWord
    private let rank: LockRank
    private let cell: Cell<Value>

    public init(_ value: consuming Value, rank: LockRank = .object) {
        word = LockWord()
        self.rank = rank
        cell = Cell(value)
    }

    /// Runs `body` with the value, and with a context that can take further spin locks.
    public borrowing func withLock<C: Context & ~Copyable, R: ~Copyable, E: Error>(
        _ context: inout C, _ body: (inout Value, inout Spinning) throws(E) -> R
    ) throws(E) -> R {
        let interrupts = interrupts_mask()
        defer { restoreInterrupts(interrupts) }
        return try whileTaken(body)
    }

    /// The same, and then runs `next` with the lock released and interrupts still masked.
    /// That is how a thread goes to sleep: whoever takes the lock after it may wake it, but
    /// nothing on this CPU comes in between.
    public borrowing func withLock<C: Context & ~Copyable, R: ~Copyable, E: Error>(
        _ context: inout C, thenMasked next: (borrowing R, inout Masked) -> Void,
        _ body: (inout Value, inout Spinning) throws(E) -> R
    ) throws(E) -> R {
        let interrupts = interrupts_mask()
        defer { restoreInterrupts(interrupts) }
        let result = try whileTaken(body)
        // Sound: they are masked until this function returns.
        var masked = unsafe Masked()
        next(result, &masked)
        return result
    }

    /// Interrupts are masked.
    private borrowing func whileTaken<R: ~Copyable, E: Error>(
        _ body: (inout Value, inout Spinning) throws(E) -> R
    ) throws(E) -> R {
        #if KANE_DEBUG
        lock_check(rank.rawValue, true)
        #endif
        word.take()
        defer {
            word.give()
            #if KANE_DEBUG
            lock_check(rank.rawValue, false)
            #endif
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
