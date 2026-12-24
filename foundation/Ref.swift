// SPDX-License-Identifier: BSD-2-Clause
import Synchronization

/// How many references an object has. It behaves as refcount(9): when it overflows, or is
/// released too often, it sticks at a high value. The object then leaks, and is never freed
/// while in use.
public struct RefCount: ~Copyable {
    private let count: Atomic<UInt32>
    private static var saturated: UInt32 { 3 << 30 }

    /// One reference: that of whoever makes the object.
    @inline(__always) public init() { count = Atomic(1) }

    /// For tests of what happens near the limit.
    init(startingAt value: UInt32) { count = Atomic(value) }

    var value: UInt32 { count.load(ordering: .relaxed) }

    /// The caller has a reference already.
    func acquire() {
        // Relaxed: the caller's own reference keeps the object, so nothing needs ordering.
        let old = count.wrappingAdd(1, ordering: .relaxed).oldValue
        if old >= 1 << 31 { count.store(Self.saturated, ordering: .relaxed) }
    }

    /// True when this was the last reference, and the caller must destroy the object.
    func release() -> Bool {
        // Releasing: what was done through this reference comes before the destruction.
        let old = count.wrappingSubtract(1, ordering: .releasing).oldValue
        if old == 0 || old >= 1 << 31 {
            // Relaxed: the object is never freed now, so nothing follows from the value.
            count.store(Self.saturated, ordering: .relaxed)
            return false
        }
        if old != 1 { return false }
        // Pairs with every other reference's release.
        atomicMemoryFence(ordering: .acquiring)
        return true
    }
}

/// An object that is shared, and carries its own count.
public protocol Counted: ~Copyable {
    var references: RefCount { borrow }
}

/// One counted reference to a shared object. The last one to end destroys the object, with
/// no context: an object whose ending must sleep needs a step of its own before that.
@safe @frozen public struct Ref<Object: Counted & ~Copyable>: ~Copyable, @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<Object>

    /// Moves a new object to memory of its own. Nil, and the object is gone, when there is none.
    public init?(_ object: consuming Object) {
        // Sound: the memory is new, large enough for an Object, and gets one at once.
        guard let place = unsafe allocate(Object.self) else { return nil }
        unsafe place.initialize(to: object)
        unsafe pointer = place
    }

    // Sound: only stored. `share` has counted the reference.
    private init(sharing pointer: UnsafeMutablePointer<Object>) { unsafe self.pointer = pointer }

    /// Where the object is, which stays the same as long as there is a reference.
    // Sound: only the address.
    public var address: UInt { unsafe UInt(bitPattern: pointer) }

    /// The reference now belongs to whoever writes the address down, and `init(adopting:)`
    /// makes it again.
    public consuming func leak() -> UInt {
        let address = address
        discard self
        return address
    }

    /// `address` came from `leak`, and nobody else will adopt it.
    @unsafe public init(adopting address: UInt) {
        // Sound: it was a reference's, which is still counted.
        unsafe pointer = UnsafeMutablePointer(bitPattern: address)!
    }

    public var object: Object {
        // Sound: this reference is counted, so the object outlives any borrow of it.
        @_unsafeSelfDependentResult borrow { unsafe pointer.pointee }
    }

    /// Another reference to the same object.
    public borrowing func share() -> Ref {
        object.references.acquire()
        // Sound: the count that the new reference gives back was taken above.
        return unsafe Ref(sharing: pointer)
    }

    deinit {
        // Sound: the count says that nobody else has the object.
        if object.references.release() { unsafe destroy(pointer) }
    }
}
