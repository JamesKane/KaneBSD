// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

/// A value that belongs to one thread, which lends it to what it calls
/// (docs/lld/syscall-path.md, The program thread's record). Any other thread that asks for it
/// is a panic, and so is asking again while it is lent.
public struct ThreadOwned<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    /// The owner, and `lent` beside it. 0: nobody has adopted it yet.
    private let word = Atomic<UInt64>(0)
    private let cell: Cell<Value?>

    /// Threads are at even addresses.
    private static var lent: UInt64 { 1 }

    /// Whoever makes it need not be the thread it is for: a new thread adopts its own.
    public init(_ value: consuming Value) { cell = Cell(value) }

    borrowing func adopt(by thread: ThreadRef) {
        // Relaxed, here and below: only one thread ever gets further, and what made the value
        // reached that thread when it was started.
        let isNew = word.compareExchange(expected: 0, desired: thread.rawValue, ordering: .relaxed).exchanged
        precondition(isNew, "a thread's value is adopted twice")
    }

    borrowing func lend<R: ~Copyable, E: Error>(
        to thread: ThreadRef, _ body: (inout Value) throws(E) -> R
    ) throws(E) -> R {
        begin(thread)
        defer { word.store(thread.rawValue, ordering: .relaxed) }
        // Sound: the running thread owns it and has not lent it, so this is the only access.
        return try unsafe cell.withValue { (value) throws(E) -> R in
            if value == nil { panic("a thread's value is used after it was taken") }
            return try body(&value!)
        }
    }

    borrowing func take(by thread: ThreadRef) -> Value {
        begin(thread)
        defer { word.store(thread.rawValue, ordering: .relaxed) }
        // Sound: as in `lend`.
        return unsafe cell.withValue { value in
            guard let taken = value.take() else { panic("a thread's value is taken twice") }
            return taken
        }
    }

    private borrowing func begin(_ thread: ThreadRef) {
        let isFree = word.compareExchange(
            expected: thread.rawValue, desired: thread.rawValue | Self.lent, ordering: .relaxed).exchanged
        precondition(isFree && thread != .none, "a thread's value is another's, or is lent already")
    }
}

#if hasFeature(Embedded)
extension ThreadOwned where Value: ~Copyable {
    /// It belongs to the running thread from now on. Once.
    public borrowing func adopt() { adopt(by: KernelWorld().currentThread()) }

    /// Lends the value until `body` returns.
    public borrowing func withValue<R: ~Copyable, E: Error>(_ body: (inout Value) throws(E) -> R) throws(E) -> R {
        try lend(to: KernelWorld().currentThread(), body)
    }

    /// The end: the value moves to the caller, and nothing is left to lend.
    public borrowing func take() -> Value { take(by: KernelWorld().currentThread()) }
}
#endif
