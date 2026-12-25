// SPDX-License-Identifier: BSD-2-Clause
import Synchronization

// Values outside of the lock that guards them, such as each process's place in the tree
// (docs/lld/process-lifecycle.md, The parts).

/// The value of a lock that also guards cells elsewhere. Nobody gets an `inout` to it but by
/// taking the lock, and no two that exist at once have the same key. The key never changes.
public protocol CellGuard: ~Copyable {
    var cellKey: UInt64 { get }
}

/// A value that is reached only with `inout` to the value of the lock that guards it. The key
/// says which lock that is, where many have values of one type: the wrong one is a panic.
@safe public struct GuardedCell<Value: ~Copyable, Guard: CellGuard & ~Copyable>: ~Copyable, @unchecked Sendable {
    private let key: Atomic<UInt64>
    private let cell: Cell<Value>

    public init(_ value: consuming Value, key: UInt64) {
        self.key = Atomic(key)
        cell = Cell(value)
    }

    /// One cell at a time: `body` cannot use the guard, which this call has.
    public borrowing func withValue<R: ~Copyable, E: Error>(
        _ guardian: inout Guard, _ body: (inout Value) throws(E) -> R
    ) throws(E) -> R {
        check(guardian)
        // Sound: the guard is the one of the cell's lock, and `inout` for as long as this
        // runs. So the lock is held, and no other call for this cell is under way.
        return try unsafe cell.withValue { (value) throws(E) -> R in try body(&value) }
    }

    /// From now on the lock whose guard has the key `next` guards the cell.
    public borrowing func pass(_ guardian: inout Guard, to next: UInt64) {
        check(guardian)
        // Releasing: the next guard's holder sees what this one's did.
        key.store(next, ordering: .releasing)
    }

    private borrowing func check(_ guardian: borrowing Guard) {
        // Acquiring: pairs with `pass`. Whoever has another guard finds another key at every
        // time, since only the holder of the right one changes it.
        precondition(key.load(ordering: .acquiring) == guardian.cellKey, "a value is reached with another's lock")
    }
}

/// An object with a number that no other object of its type ever has.
public protocol Numbered: Counted, ~Copyable {
    var serial: UInt64 { get }
}

/// An object, named without a count. Whoever ends the object sees to it, with the guard, that
/// nobody names it any more. So with the guard it is still there. The number is compared at
/// each use, which finds most names that were kept too long.
@safe public struct GuardedRef<Object: Numbered & ~Copyable, Guard: CellGuard & ~Copyable>: Equatable, BitwiseCopyable,
    Sendable {
    private let address: UInt
    public let serial: UInt64

    public init(_ object: borrowing Ref<Object>, _ guardian: inout Guard) {
        address = object.address
        serial = object.object.serial
    }

    /// `body` gets the guard back, for the object's cells.
    public func withObject<R: ~Copyable, E: Error>(
        _ guardian: inout Guard, _ body: (borrowing Object, inout Guard) throws(E) -> R
    ) throws(E) -> R {
        let object = reference(&guardian)
        return try body(object.object, &guardian)
    }

    /// A reference that is counted, for whoever keeps the object when the lock is let go.
    public func reference(_ guardian: inout Guard) -> Ref<Object> {
        // Sound: the object's own reference in the structure keeps it, by the rule above. It
        // is only looked at, and leaked again.
        let named = unsafe Ref<Object>(adopting: address)
        precondition(named.object.serial == serial, "an object is named after its end")
        let mine = named.share()
        _ = named.leak()
        return mine
    }
}
