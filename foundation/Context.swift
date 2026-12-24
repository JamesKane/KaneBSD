// SPDX-License-Identifier: BSD-2-Clause
import CFoundation

/// Proof of what the running code may do (docs/design/05-execution.md).
///
/// A context has no size and cannot be copied. It is always passed `inout`: whoever lends
/// it to a lock cannot use it until the lock is released. Passed `borrowing`, it could be
/// captured by the lock's closure, and would prove nothing.
///
/// `inout Sleepable` in a signature: may sleep. `inout some Context`: runs anywhere. None:
/// takes no lock. A `deinit` has none, so nothing that ends by itself can sleep.
public protocol Context: ~Copyable {}

/// A thread that holds no spin lock.
public struct Sleepable: ~Copyable, Context {
    /// Only where a thread begins, or enters the kernel.
    @unsafe @inline(__always) public init() {}
}

/// A context in which the running code stays on its CPU, so what belongs to the CPU may be
/// used. Who holds one cannot sleep.
public protocol StaysPut: Context, ~Copyable {}

/// Code inside a spin lock.
public struct Spinning: ~Copyable, StaysPut {
    /// Only for a lock that masks interrupts and waits by spinning.
    @unsafe @inline(__always) public init() {}
}

/// Code that has masked interrupts for a moment. See `withInterruptsMasked`.
public struct Masked: ~Copyable, StaysPut {
    @unsafe @inline(__always) init() {}
}

/// Code that may be interrupted, and is not preempted.
public struct Pinned: ~Copyable, StaysPut {
    /// Only for the scheduler, which keeps the promise.
    @unsafe @inline(__always) public init() {}
}

/// A primary interrupt handler.
public struct InInterrupt: ~Copyable, StaysPut {
    /// Only where an interrupt enters the kernel.
    @unsafe @inline(__always) public init() {}
}

/// Runs `body` with interrupts masked. It needs no proof from its caller, since code may do
/// this anywhere, so it is how something without a context takes a spin lock.
@inline(__always) public func withInterruptsMasked<R: ~Copyable, E: Error>(
    _ body: (inout Masked) throws(E) -> R
) throws(E) -> R {
    let interrupts = interrupts_mask()
    defer { restoreInterrupts(interrupts) }
    // Sound: they are masked until `body` has returned.
    var masked = unsafe Masked()
    return try body(&masked)
}

/// Puts the mask back to what `interrupts_mask` returned. If interrupts are on then, whoever
/// was asked to run meanwhile gets the CPU.
@inline(__always) func restoreInterrupts(_ state: UInt64) {
    interrupts_restore(state)
    if interrupts_were_on(state) { interrupts_on_again() }
}
