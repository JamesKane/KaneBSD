// SPDX-License-Identifier: BSD-2-Clause
// Not for the build machine: only Embedded Swift makes a closure in generic code without a
// context, which would have the types in it.
#if hasFeature(Embedded)
import CFoundation

/// Tells types apart: the address of what the compiler knows of a type, which is a constant
/// of its own for each.
///
/// Each module that uses a type may have a constant of its own for it. So two keys that are
/// equal are of one type, and two that differ may still be: whoever compares them makes both
/// in the module that has the type.
public struct TypeKey: Equatable, BitwiseCopyable, Sendable {
    private let address: UInt
    public init<T: ~Copyable>(_: T.Type) { address = UInt(bitPattern: ObjectIdentifier(T.self)) }
}

/// A value in memory of its own, whose type only some know. To use it as another is a panic.
@safe @frozen public struct Erased: ~Copyable, @unchecked Sendable {
    private struct Head {
        let key: TypeKey
        let end: UInt
    }
    private struct Block<Value: ~Copyable>: ~Copyable {
        // First, so that it is found without the type.
        let head: Head
        var value: Value

        /// Where `value` is: behind the head, at the next place that suits it.
        static var offset: Int {
            let head = MemoryLayout<Head>.size, alignment = MemoryLayout<Value>.alignment
            return (head + alignment - 1) & ~(alignment - 1)
        }
    }
    private typealias End = @convention(thin) (UInt) -> Void
    private struct Thick { let function: (UInt) -> Void }

    private let address: UInt

    /// `ENOMEM`, and then the value has ended.
    public init<Value: ~Copyable>(_ value: consuming Value) throws(Errno) {
        let end = Thick(function: { address in
            // Sound: `deinit` calls it once, with the address of this type's block.
            unsafe destroy(UnsafeMutablePointer<Block<Value>>(bitPattern: address)!)
        })
        // Sound: a function value is its code and its context.
        let words = unsafe unsafeBitCast(end, to: (UInt, UInt).self)
        precondition(words.1 == 0, "an end that captures")
        // Sound: new memory for a block, which gets one at once.
        guard let place = unsafe allocate(Block<Value>.self) else { throw .ENOMEM }
        // Sound: the same.
        unsafe place.initialize(to: Block(head: Head(key: TypeKey(Value.self), end: words.0), value: value))
        address = UInt(bitPattern: place)
    }

    /// Of a word that `leak` gave, and that nobody else adopts.
    @unsafe public init(adopting address: UInt) { self.address = address }

    public consuming func leak() -> UInt {
        let address = address
        discard self
        return address
    }

    deinit {
        // Sound: the head is first in the block, and its code is that of `init`'s closure.
        unsafe unsafeBitCast(UnsafePointer<Head>(bitPattern: address)!.pointee.end, to: End.self)(address)
    }

    public func holds<Value: ~Copyable>(_: Value.Type) -> Bool {
        // Sound: this value's own block.
        unsafe Self.holds(Value.self, at: address)
    }

    /// The value itself. A panic for another type.
    public consuming func take<Value: ~Copyable>(as _: Value.Type) -> Value {
        // Sound: this value's block, whose type `place` checks. The value is moved out, and
        // `deinit` does not run, so only the memory is left to give back.
        let place = unsafe Self.place(of: Value.self, at: address), start = address
        discard self
        // Sound: the same.
        let value = unsafe place.move()
        // Sound: `allocate` gave this much for a block.
        unsafe memory_free(UnsafeMutableRawPointer(bitPattern: start)!, MemoryLayout<Block<Value>>.size, MemoryLayout<Block<Value>>.alignment)
        return value
    }

    public subscript<Value: ~Copyable>(as _: Value.Type) -> Value {
        @_unsafeSelfDependentResult borrow {
            // Sound: the block is this value's, and the call below checks its type.
            unsafe Self.place(of: Value.self, at: address).pointee
        }
        @_unsafeSelfDependentResult mutate {
            // Sound: the same, and this is held exclusively.
            unsafe &Self.place(of: Value.self, at: address).pointee
        }
    }

    // For whoever keeps the address, and knows by other means that it is good.

    @unsafe public static func holds<Value: ~Copyable>(_: Value.Type, at address: UInt) -> Bool {
        // Sound: the caller's address of a block, whose head is first.
        unsafe UnsafePointer<Head>(bitPattern: address)!.pointee.key == TypeKey(Value.self)
    }

    /// Where the value is. A panic for another type.
    @unsafe public static func place<Value: ~Copyable>(of _: Value.Type, at address: UInt) -> UnsafeMutablePointer<Value> {
        // Sound: the caller's address of a block.
        guard unsafe holds(Value.self, at: address) else { panic("a value is used as one of another type") }
        // Sound: a block of this type, so the value lies where the layout says.
        return unsafe (UnsafeMutableRawPointer(bitPattern: address)! + Block<Value>.offset).assumingMemoryBound(to: Value.self)
    }
}
#endif
