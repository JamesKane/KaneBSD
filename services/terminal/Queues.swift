// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The two queues of a terminal, with the places and the limits of stock's `tty_inq.c` and
// `tty_outq.c`. Stock keeps a list of blocks, and counts places from the start of the first;
// here it is one ring, and a block that stock gives back moves the ring's start. That decides
// when a queue is full and how much one pass of `read` can take, so it is followed exactly.

/// What `tty_watermarks` gives a queue: 200 ms of the speed, in whole blocks.
func queueCapacity(speed: UInt32, block: Int) -> Int {
    let bytes = min(Int(speed / 5), 65536)
    return (bytes + block - 1) / block * block
}

private func table(_ count: Int) throws(Errno) -> Table<UInt8> {
    var bytes = try Table<UInt8>(capacity: count)
    for _ in 0..<count { try bytes.append(0) }
    return bytes
}

/// What has arrived and is not read: a line that is being edited after `lineStart`, and
/// before it what `read` may have.
public struct InputQueue: ~Copyable {
    static var block: Int { 128 }
    private var bytes: Table<UInt8>
    private var quotes: Table<UInt8>
    /// Where in the ring place 0 is.
    private var base = 0
    public private(set) var begin = 0, lineStart = 0, reprint = 0, end = 0
    public let capacity: Int

    public init(capacity: Int) throws(Errno) {
        precondition(capacity % Self.block == 0)
        let bytes = try table(capacity)
        let quotes = try table(capacity)
        self.capacity = capacity
        self.bytes = bytes
        self.quotes = quotes
    }

    private func at(_ place: Int) -> Int {
        let index = base + place
        return index >= capacity ? index - capacity : index
    }

    subscript(place: Int) -> UInt8 { bytes[at(place)] }
    func isQuoted(_ place: Int) -> Bool { quotes[at(place)] != 0 }

    /// What `read` may have.
    public var canonicalized: Int { lineStart - begin }
    public var bytesLeft: Int { capacity - end }

    /// All of `byte`, or nothing.
    mutating func write(_ byte: UInt8, quoted: Bool) {
        let index = at(end)
        bytes[index] = byte
        quotes[index] = quoted ? 1 : 0
        end += 1
    }

    mutating func canonicalize() { (lineStart, reprint) = (end, end) }

    /// After the last character that `isBreak` accepts and that is not quoted: it may move
    /// the line's start back.
    mutating func canonicalize(isBreak: (UInt8) -> Bool) {
        if end == 0 { return }
        var place = end
        var found = begin
        while place > begin {
            place -= 1
            if isBreak(self[place]) && !isQuoted(place) {
                found = place + 1
                break
            }
        }
        (lineStart, reprint) = (found, found)
    }

    /// Looks in the first block, at most `most` bytes, for one that `isBreak` accepts.
    /// How many there are up to and with it, or all that were looked at.
    func find(most: Int, isBreak: (UInt8) -> Bool) -> (count: Int, found: UInt8?) {
        let limit = min(min(Self.block, lineStart), begin + most)
        var place = begin
        while place < limit {
            if isBreak(self[place]) && !isQuoted(place) { return (place - begin + 1, self[place]) }
            place += 1
        }
        return (max(limit - begin, 0), nil)
    }

    /// Takes at most `count` bytes out of the first block, of those that may be read, and
    /// puts all but the last `trimmed` of them into `into`. How many it put there.
    mutating func take(_ count: Int, trimmed: Int, into: inout MutableRawSpan) -> Int {
        if begin == lineStart || count == 0 { return 0 }
        let stop = min(min(lineStart, begin + count), Self.block)
        let kept = max(stop - begin - trimmed, 0)
        for index in 0..<kept { into.storeBytes(of: self[begin + index], toByteOffset: index, as: UInt8.self) }
        if stop == Self.block || stop == end {
            // The block is used up.
            base = at(Self.block)
            begin = 0
            lineStart = max(lineStart - Self.block, 0)
            reprint = max(reprint - Self.block, 0)
            end = max(end - Self.block, 0)
        } else {
            begin = stop
        }
        return kept
    }

    /// The last character of the line that is being edited, if it has one.
    var last: (byte: UInt8, isQuoted: Bool)? {
        if lineStart == end { return nil }
        return (self[end - 1], isQuoted(end - 1))
    }

    mutating func removeLast() {
        precondition(lineStart < end)
        end -= 1
    }

    mutating func flush() {
        (begin, lineStart, reprint, end) = (0, 0, 0, 0)
        // Passwords do not stay.
        for index in 0..<capacity { bytes[index] = 0 }
    }

    mutating func markReprint() { reprint = end }
    mutating func resetReprint() { reprint = lineStart }
}

/// What waits to go out.
public struct OutputQueue: ~Copyable {
    static var block: Int { 248 }
    private var bytes: Table<UInt8>
    private var base = 0
    private var begin = 0, end = 0
    public let capacity: Int

    public init(capacity: Int) throws(Errno) {
        precondition(capacity % Self.block == 0)
        let bytes = try table(capacity)
        self.capacity = capacity
        self.bytes = bytes
    }

    private func at(_ place: Int) -> Int {
        let index = base + place
        return index >= capacity ? index - capacity : index
    }

    public var count: Int { end - begin }
    public var bytesLeft: Int { capacity - end }

    private mutating func put(_ byte: UInt8) {
        bytes[at(end)] = byte
        end += 1
    }

    /// As much of it as there is room for. Returns how much that was.
    mutating func write(_ from: RawSpan) -> Int {
        let count = min(from.byteCount, bytesLeft)
        for index in 0..<count { put(from.load(fromByteOffset: index, as: UInt8.self)) }
        return count
    }

    /// All or nothing.
    @discardableResult
    mutating func writeWhole(_ from: RawSpan) -> Bool {
        if from.byteCount > bytesLeft { return false }
        _ = write(from)
        return true
    }

    @discardableResult
    mutating func writeWhole(_ byte: UInt8) -> Bool {
        if bytesLeft < 1 { return false }
        put(byte)
        return true
    }

    /// The byte `index` places after the first, which is below `count`.
    public subscript(index: Int) -> UInt8 {
        precondition(index >= 0 && index < count)
        return bytes[at(begin + index)]
    }

    public mutating func remove(_ number: Int) {
        precondition(number >= 0 && number <= count)
        var left = number
        while left > 0 {
            let step = min(left, Self.block - begin)
            begin += step
            left -= step
            if begin == Self.block || begin == end {
                base = at(Self.block)
                begin = 0
                end = max(end - Self.block, 0)
            }
        }
    }

    mutating func flush() { (begin, end) = (0, 0) }
}
