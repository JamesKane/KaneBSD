// SPDX-License-Identifier: BSD-2-Clause
import CFoundation

/// A table whose capacity is fixed when it is made, so that running out of memory is an
/// error at one place, and adding to it never allocates.
///
/// It is made of pieces of at most 64 KiB, the most that `memory_allocate` gives, and a
/// directory of the pieces. So its elements are not one run of memory, and there is no
/// `Span` of them. An index outside `0..<count` traps.
@safe public struct Table<Element: ~Copyable>: ~Copyable {
    private static var pieceBytes: Int { 65536 }

    /// Elements in a piece, as a power of two: an index is then a shift and a mask.
    private static var shift: Int {
        let fit = pieceBytes / MemoryLayout<Element>.stride
        return fit < 1 ? 0 : Int.bitWidth - 1 - fit.leadingZeroBitCount
    }

    private let pieces: UnsafeMutablePointer<UnsafeMutablePointer<Element>>?
    public let capacity: Int
    public private(set) var count: Int

    /// `ENOMEM` when there is no memory for `capacity` elements.
    public init(capacity: Int) throws(Errno) {
        // Sound: a directory for this capacity, which the table gives back.
        unsafe pieces = try Self.make(capacity)
        self.capacity = capacity
        count = 0
    }

    /// The directory and the pieces, or nothing at all.
    private static func make(_ capacity: Int) throws(Errno) -> UnsafeMutablePointer<UnsafeMutablePointer<Element>>? {
        let perPiece = 1 << shift
        guard capacity >= 0, MemoryLayout<Element>.stride <= pieceBytes else { throw .ENOMEM }
        let number = capacity == 0 ? 0 : (capacity - 1) >> shift + 1
        guard number <= pieceBytes / MemoryLayout<Int>.stride else { throw .ENOMEM }
        guard number > 0 else { return nil }
        // Sound: the memory is new, and as large and as aligned as `number` pointers.
        guard let directory = unsafe take(number * MemoryLayout<Int>.stride, MemoryLayout<Int>.alignment)?
            .bindMemory(to: UnsafeMutablePointer<Element>.self, capacity: number) else { throw .ENOMEM }
        for index in 0..<number {
            let elements = min(perPiece, capacity - index * perPiece)
            // Sound: as above, for `elements` elements. None is read before it is made.
            guard let piece = unsafe take(elements * MemoryLayout<Element>.stride, MemoryLayout<Element>.alignment)?
                .bindMemory(to: Element.self, capacity: elements) else {
                // Sound: the pieces before this one were made just above, and hold nothing.
                unsafe free(directory, pieces: index, capacity: capacity)
                throw .ENOMEM
            }
            // Sound: `index` is below the number of pointers the directory has room for.
            unsafe (directory + index).initialize(to: piece)
        }
        // Sound: every pointer in it is to a piece.
        return unsafe directory
    }

    /// Adds an element. `ENOSPC` when the table is full, and the element is then destroyed.
    public mutating func append(_ element: consuming Element) throws(Errno) {
        guard count < capacity else { throw .ENOSPC }
        // Sound: below the capacity there is memory, and at `count` no element is in it.
        unsafe place(count).initialize(to: element)
        count += 1
    }

    /// Takes the last element out. Nil when there is none.
    public mutating func popLast() -> Element? {
        guard count > 0 else { return nil }
        count -= 1
        // Sound: the element at `count` was made, and is no longer counted as one.
        return unsafe place(count).move()
    }

    public subscript(index: Int) -> Element {
        @_unsafeSelfDependentResult borrow {
            precondition(index >= 0 && index < count)
            // Sound: an element below `count` has been made, and lives as long as the table.
            return unsafe place(index).pointee
        }
        @_unsafeSelfDependentResult mutate {
            precondition(index >= 0 && index < count)
            // Sound: as above, and the table is held exclusively.
            return unsafe &place(index).pointee
        }
    }

    private func place(_ index: Int) -> UnsafeMutablePointer<Element> {
        // Sound: the callers give an index below the capacity, so its piece exists.
        unsafe pieces.unsafelyUnwrapped[index >> Self.shift] + (index & (1 << Self.shift - 1))
    }

    /// Gives back the first `number` pieces of a directory, and the directory.
    private static func free(_ directory: UnsafeMutablePointer<UnsafeMutablePointer<Element>>, pieces number: Int,
                             capacity: Int) {
        let perPiece = 1 << shift
        for index in 0..<number {
            let elements = min(perPiece, capacity - index * perPiece)
            // Sound: the caller promises that nothing uses the piece any more.
            unsafe give(directory[index], elements * MemoryLayout<Element>.stride, MemoryLayout<Element>.alignment)
        }
        let all = (capacity - 1) >> shift + 1
        // Sound: the directory was taken with room for all pieces, and nothing uses it any more.
        unsafe give(directory, all * MemoryLayout<Int>.stride, MemoryLayout<Int>.alignment)
    }

    deinit {
        // Sound: the pointer is only compared, and then used by the table's end.
        guard let directory = unsafe pieces else { return }
        for index in 0..<count {
            // Sound: the elements below `count` were made, and the table ends here.
            unsafe _ = place(index).deinitialize(count: 1)
        }
        // Sound: every element has ended, and nothing can borrow from a table that ends.
        unsafe Self.free(directory, pieces: (capacity - 1) >> Self.shift + 1, capacity: capacity)
    }
}

extension Table where Element == UInt8 {
    /// The bytes of a table that is one piece, of at most 64 KiB, as one run.
    public var contiguousBytes: RawSpan {
        @_lifetime(borrow self) borrowing get {
            precondition(capacity <= 65536, "a table in pieces has no span")
            // Sound: the first piece holds all `count` bytes, which have been made. A table of
            // no room has no piece, and no byte of the address that stands for it is read.
            let span = unsafe RawSpan(_unsafeStart: capacity == 0 ? UnsafeRawPointer(bitPattern: 1)! : UnsafeRawPointer(place(0)), byteCount: count)
            // Sound: the piece stays as long as the table is borrowed.
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }

    public var mutableContiguousBytes: MutableRawSpan {
        @_lifetime(&self) mutating get {
            precondition(capacity <= 65536, "a table in pieces has no span")
            // Sound: as above, and the table is held exclusively.
            let span = unsafe MutableRawSpan(_unsafeStart: capacity == 0 ? UnsafeMutableRawPointer(bitPattern: 1)! : UnsafeMutableRawPointer(place(0)), byteCount: count)
            // Sound: the piece stays as long as the table is held.
            return unsafe _overrideLifetime(span, mutating: &self)
        }
    }
}

extension Table: @unchecked Sendable where Element: Sendable & ~Copyable {}

extension Table where Element: BitwiseCopyable {
    /// The `count` elements from `first`, or as many of them as the table has.
    @_lifetime(borrow self)
    public borrowing func slice(first: Int, count wanted: Int) -> TableSlice<Element> {
        let first = min(max(first, 0), count)
        // Sound: the slice borrows the table, and stays inside what has been made.
        return unsafe TableSlice(pieces: pieces, shift: Self.shift, first: first, count: min(max(wanted, 0), count - first),
                                 table: self)
    }
}

/// A part of a table: its pieces, a first index and a count.
@safe public struct TableSlice<Element: BitwiseCopyable>: ~Escapable {
    private let pieces: UnsafeMutablePointer<UnsafeMutablePointer<Element>>?
    private let shift: Int
    private let first: Int
    public let count: Int

    @unsafe @_lifetime(borrow table)
    fileprivate init(pieces: UnsafeMutablePointer<UnsafeMutablePointer<Element>>?, shift: Int, first: Int, count: Int,
                     table: borrowing Table<Element>) {
        // Sound: only stored, for as long as the table is borrowed.
        unsafe self.pieces = pieces
        self.shift = shift
        self.first = first
        self.count = count
    }

    public var isEmpty: Bool { count == 0 }

    public subscript(index: Int) -> Element {
        precondition(index >= 0 && index < count)
        let place = first + index
        // Sound: the element is inside what the table had when it was borrowed.
        return unsafe pieces.unsafelyUnwrapped[place >> shift][place & (1 << shift - 1)]
    }
}

extension StaticString {
    /// The bytes of the text. Here, so that modules without unsafe code can compare what
    /// they read with a name written in the source.
    public var bytes: RawSpan {
        @_lifetime(immortal) get {
            // Sound: a literal's pointer is to that many bytes, which are never freed.
            let span = unsafe RawSpan(_unsafeStart: utf8Start, byteCount: utf8CodeUnitCount)
            // Sound: so they may outlive anything.
            return unsafe _overrideLifetime(span, borrowing: ())
        }
    }
}

// The one place that asks for memory and gives it back.

private func take(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    // Sound: the size is above zero and the alignment a power of two.
    unsafe memory_allocate(size, alignment)
}

@unsafe private func give(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    // Sound: the caller promises that the memory came from `take` with this size and alignment.
    unsafe memory_free(memory, size, alignment)
}
