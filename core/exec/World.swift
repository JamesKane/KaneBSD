// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What code that races is written against. The kernel supplies one world, and the model
// checker another, so the checker runs the kernel's own code (docs/lld/threads.md, Tests).

public enum LoadOrder: Sendable { case relaxed, acquiring, sequentiallyConsistent }
public enum StoreOrder: Sendable { case relaxed, releasing, sequentiallyConsistent }
public enum UpdateOrder: Sendable { case relaxed, acquiring, releasing, acquiringAndReleasing, sequentiallyConsistent }

/// An atomic word. The order is always written as a literal, so it costs nothing.
public protocol AtomicWord: ~Copyable {
    func load(_ order: LoadOrder) -> UInt64
    func store(_ value: UInt64, _ order: StoreOrder)
    /// These return the old value.
    func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64
    func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64
    func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64
    func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64
    func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64
    /// True if it held `expected`, and so holds `value` now. When it fails, it is a relaxed load.
    func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool
}

/// A word that a lock or masked interrupts guard. Using it without them is a data race,
/// which the checker finds.
public protocol PlainWord: ~Copyable {
    func load() -> UInt64
    func store(_ value: UInt64)
}

public protocol World {
    associatedtype Word: AtomicWord & ~Copyable
    associatedtype Plain: PlainWord & ~Copyable
    /// A spin lock. It holds nothing: the comment beside it names what it guards.
    associatedtype Lock: ~Copyable

    /// The names are for the checker's messages.
    func makeWord(_ name: StaticString, _ value: UInt64) -> Word
    func makePlain(_ name: StaticString, _ value: UInt64) -> Plain
    func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock

    func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R
    func masked<R>(_ body: (inout Masked) -> R) -> R
    /// The thread stays on this CPU and is not preempted. Interrupts are as they were.
    func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R

    func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int
    /// It may be out of date by the time it is used.
    func cpuHint() -> Int

    /// Spins until `isDone` accepts the word, and loads that value acquiring. For every loop
    /// that only waits: in the checker, a loop of loads never ends.
    func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool)
    /// Sequentially consistent. The walkers of other CPUs' page tables respect it too.
    func fence()
    func interrupt(_ cpu: Int, _ kind: InterCpu)
}
