// SPDX-License-Identifier: BSD-2-Clause

/// A value that can be changed through a shared reference to its owner. For locks only.
///
/// `@_rawLayout` is what makes this right. The compiler takes a plain stored value for
/// constant while it is borrowed, and drops writes made through a cast pointer without a
/// warning (tests/probes/InlineLockedValue.swift). It assumes nothing about raw storage.
/// Swift's own `Atomic` is built the same way. SE-0556's `Cell` replaces this when it ships.
@_rawLayout(like: Value, movesAsLike) @safe
struct Cell<Value: ~Copyable>: ~Copyable {
    @unsafe private static func place(_ cell: UnsafePointer<Self>) -> UnsafeMutablePointer<Value> {
        // Sound: the storage has the size and alignment of a Value, by the attribute.
        unsafe UnsafeMutableRawPointer(mutating: cell).assumingMemoryBound(to: Value.self)
    }

    init(_ value: consuming Value) {
        // Sound: raw storage stays where it is while its owner is being made, and nobody
        // else has it yet.
        unsafe Self.place(withUnsafePointer(to: self) { unsafe $0 }).initialize(to: value)
    }

    deinit {
        // Sound: `init` made the value, and nobody else has the cell any more.
        withUnsafePointer(to: self) { _ = unsafe Self.place($0).deinitialize(count: 1) }
    }

    /// Two calls for one cell must not overlap. The lock around it sees to that.
    @unsafe borrowing func withValue<R: ~Copyable, E: Error>(_ body: (inout Value) throws(E) -> R) throws(E) -> R {
        // Sound: the caller promises that this is the only access.
        try withUnsafePointer(to: self) { (cell) throws(E) -> R in
            try unsafe body(&Self.place(cell).pointee)
        }
    }
}
