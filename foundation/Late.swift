// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// A global that is made at a known point of the boot.
///
/// Swift makes any other global that is not a plain constant at its first use, through
/// `swift_once`. An interrupt that arrives during that use and needs the same global would
/// wait for ever. The build refuses a module that has one (cmake/CheckForbiddenCode.cmake).
@safe public struct Late<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let address: Atomic<UInt>

    /// Always inlined: only then is the global plain data (tests/probes/StaticGlobal.swift).
    @inline(__always) public init() { address = Atomic(0) }

    /// Makes the value, once. `EBUSY` when it was made before.
    public func start(_ value: consuming Value) throws(Errno) {
        // Sound: the memory is new, large enough for a Value, and gets one before it is shown.
        guard let place = unsafe allocate(Value.self) else { throw .ENOMEM }
        unsafe place.initialize(to: value)
        // Releasing: whoever loads the address below sees the value.
        guard address.compareExchange(expected: 0, desired: UInt(bitPattern: place), ordering: .releasing).exchanged else {
            // Sound: made just above, and never shown to anyone.
            unsafe destroy(place)
            throw .EBUSY
        }
    }

    /// Relaxed: for code that can do without the value. Whoever uses it loads the address again.
    public var isStarted: Bool { address.load(ordering: .relaxed) != 0 }

    /// Traps when the value has not been made.
    public var value: Value {
        // Sound: the address is of a Value that is never destroyed, so it outlives any borrow.
        @_unsafeSelfDependentResult borrow {
            // Acquiring: pairs with `start`.
            unsafe UnsafePointer<Value>(bitPattern: address.load(ordering: .acquiring))!.pointee
        }
    }
}

/// Memory for one value, not yet initialised. Public for the lib modules whose structures
/// are made of values in memory of their own.
@unsafe public func allocate<T: ~Copyable>(_ type: T.Type) -> UnsafeMutablePointer<T>? {
    // Sound: the memory has the size and alignment of a T.
    unsafe memory_allocate(max(MemoryLayout<T>.size, 1), MemoryLayout<T>.alignment)?.bindMemory(to: T.self, capacity: 1)
}

/// Ends a value that lives in memory from `allocate`, and gives the memory back.
@unsafe public func destroy<T: ~Copyable>(_ place: UnsafeMutablePointer<T>) {
    // Sound: the caller promises that it is the last to use the value.
    unsafe place.deinitialize(count: 1)
    unsafe memory_free(place, max(MemoryLayout<T>.size, 1), MemoryLayout<T>.alignment)
}
