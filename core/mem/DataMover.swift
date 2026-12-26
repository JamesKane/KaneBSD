// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Memory at the other end of a `read` or `write`: the kernel's own, or pages of a program
/// that are held. Never a program's address, so a vnode's lock may be held while it is used.
/// It knows how far it has got.
@safe public struct DataMover: ~Copyable, ~Escapable {
    struct Piece: BitwiseCopyable {
        var start: UInt = 0
        var count: Int = 0
    }
    /// As many as 16 held pages and a kernel's buffer need.
    static var most: Int { 17 }

    private var pieces = InlineArray<17, Piece>(repeating: Piece())
    private var pieceCount = 0
    /// The piece and the place in it that come next.
    private var piece = 0
    private var place = 0
    public private(set) var remaining = 0
    public private(set) var moved = 0

    /// The kernel's memory, for a read or a write of the file.
    @_lifetime(&bytes)
    public init(_ bytes: inout MutableRawSpan) {
        // Only the address: the mover lives no longer than the exclusive borrow.
        let start = bytes.withUnsafeMutableBytes { UInt(bitPattern: $0.baseAddress) }
        pieces[0] = Piece(start: start, count: bytes.byteCount)
        (pieceCount, remaining) = (1, bytes.byteCount)
    }

    /// For held pages: whoever holds them adds the pieces.
    @_lifetime(borrow holder)
    init<Holder: ~Copyable>(holder: borrowing Holder) {}

    /// `start` is kernel memory that stays as long as the holder.
    @unsafe mutating func add(_ start: UInt, count: Int) {
        precondition(pieceCount < Self.most && count > 0 && moved == 0, "too many pieces for a data mover")
        pieces[pieceCount] = Piece(start: start, count: count)
        pieceCount += 1
        remaining += count
    }

    /// Where the next bytes are, as many as lie together and at most `limit`. They count as
    /// moved. 0 when there are none.
    private mutating func next(_ limit: Int) -> (start: UInt, count: Int) {
        while piece < pieceCount && place == pieces[piece].count { (piece, place) = (piece + 1, 0) }
        let count = piece < pieceCount ? min(min(limit, remaining), pieces[piece].count - place) : 0
        if count <= 0 { return (0, 0) }
        let start = pieces[piece].start + UInt(place)
        place += count
        moved += count
        remaining -= count
        return (start, count)
    }

    /// Lends it with no more than `limit` bytes left, and the rest is there again afterwards:
    /// for whoever may not move all of it, as under `RLIMIT_FSIZE`.
    public mutating func withLimit<R, E: Error>(_ limit: Int, _ body: (inout DataMover) throws(E) -> R) throws(E) -> R {
        let held = max(remaining - max(limit, 0), 0)
        remaining -= held
        defer { remaining += held }
        return try body(&self)
    }

    /// For a read: bytes of the file go to the caller. Returns how many there was room for.
    public mutating func take(_ bytes: RawSpan) -> Int {
        var done = 0
        while done < bytes.byteCount {
            let (to, count) = next(bytes.byteCount - done)
            if count == 0 { break }
            // Sound: both have `count` bytes, and a file's memory is not its reader's.
            bytes.withUnsafeBytes { from in
                unsafe UnsafeMutableRawPointer(bitPattern: to)!.copyMemory(from: from.baseAddress! + done, byteCount: count)
            }
            done += count
        }
        return done
    }

    /// For a read of what was never written.
    public mutating func takeZeros(_ wanted: Int) -> Int {
        var done = 0
        while done < wanted {
            let (to, count) = next(wanted - done)
            if count == 0 { break }
            // Sound: a part of a piece, which stays as long as this value.
            unsafe UnsafeMutableRawPointer(bitPattern: to)!.initializeMemory(as: UInt8.self, repeating: 0, count: count)
            done += count
        }
        return done
    }

    /// Undoes the last `count` bytes of what has moved: a `write` that took more from the
    /// caller than it could put away.
    public mutating func putBack(_ count: Int) {
        precondition(count >= 0 && count <= moved, "more is put back than has moved")
        var left = count
        while left > 0 {
            while place == 0 { (piece, place) = (piece - 1, pieces[piece - 1].count) }
            let step = min(left, place)
            place -= step
            left -= step
        }
        moved -= count
        remaining += count
    }

    /// For a write: the caller's bytes go into the file's memory. Returns how many there were.
    public mutating func give(_ into: inout MutableRawSpan) -> Int {
        let size = into.byteCount
        var done = 0
        while done < size {
            let (from, count) = next(size - done)
            if count == 0 { break }
            // Sound: as in `take`.
            into.withUnsafeMutableBytes { to in
                unsafe (to.baseAddress! + done).copyMemory(from: UnsafeRawPointer(bitPattern: from)!, byteCount: count)
            }
            done += count
        }
        return done
    }
}
