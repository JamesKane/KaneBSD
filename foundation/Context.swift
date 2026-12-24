// SPDX-License-Identifier: BSD-2-Clause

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

/// Code inside a spin lock. Made by the lock.
public struct Spinning: ~Copyable, Context {
    @unsafe @inline(__always) init() {}
}

/// A primary interrupt handler.
public struct InInterrupt: ~Copyable, Context {
    /// Only where an interrupt enters the kernel.
    @unsafe @inline(__always) public init() {}
}
