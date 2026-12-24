// SPDX-License-Identifier: BSD-2-Clause
import CFoundation

/// Writes one line to the console: `log("nvme\(unit): timeout at \(hex: address)")`.
public func log(_ message: borrowing Message) {
    var line = message.line
    line.end()
    let bytes = line.bytes.span
    // Sound: `count` never exceeds the size of the buffer, which is alive during the call.
    bytes.extracting(first: line.count).withUnsafeBufferPointer { unsafe console_write($0.baseAddress!, $0.count) }
}

/// A line of text made by string interpolation, with no `String` and no heap.
/// A type of ours joins in with an `appendInterpolation` of its own.
public struct Message: ExpressibleByStringInterpolation {
    public let line: Line

    public init(stringLiteral text: StaticString) {
        var line = Line()
        line.appendLiteral(text)
        self.line = line
    }

    public init(stringInterpolation line: Line) { self.line = line }

    public struct Line: StringInterpolationProtocol {
        /// The longest line, in bytes. What does not fit is cut, and the line ends in "…".
        public static var limit: Int { 120 }
        /// With room for the line end.
        var bytes = InlineArray<121, UInt8>(repeating: 0)
        public private(set) var count = 0
        private var isCut = false

        init() {}
        public init(literalCapacity: Int, interpolationCount: Int) {}

        // The appending functions are not inlined: there is one call for each part of
        // each message in the kernel.

        @inline(never) public mutating func append(_ byte: UInt8) {
            guard count < Self.limit else { return isCut = true }
            bytes[count] = byte
            count += 1
        }

        @inline(never) public mutating func appendLiteral(_ text: StaticString) {
            // Sound: a StaticString's pointer is to that many bytes, which are never freed.
            for index in 0..<text.utf8CodeUnitCount { append(unsafe text.utf8Start[index]) }
        }

        public mutating func appendInterpolation(_ text: StaticString) { appendLiteral(text) }

        public mutating func appendInterpolation(_ error: Errno) { appendLiteral(error.name) }

        /// Text from outside. What could move the cursor or colour the console becomes "?".
        @inline(never) public mutating func appendInterpolation(_ text: Span<UInt8>) {
            for index in text.indices { append(text[index] < 0x20 || text[index] >= 0x7f ? 0x3f : text[index]) }
        }

        public mutating func appendInterpolation(_ number: some FixedWidthInteger) {
            if number < 0 { append(0x2d) }
            append(magnitude: UInt64(truncatingIfNeeded: number.magnitude), base: 10)
        }

        /// With "0x", and no leading zeros. A negative number shows its bits.
        public mutating func appendInterpolation<N: FixedWidthInteger>(hex number: N) {
            append(0x30)
            append(0x78)
            append(magnitude: UInt64(truncatingIfNeeded: N.Magnitude(truncatingIfNeeded: number)), base: 16)
        }

        public mutating func appendInterpolation<Space>(_ address: Address<Space>) { appendInterpolation(hex: address.rawValue) }

        @inline(never) private mutating func append(magnitude: UInt64, base: UInt64) {
            var place: UInt64 = 1
            while magnitude / place >= base { place *= base }
            while place > 0 {
                let digit = UInt8(truncatingIfNeeded: magnitude / place % base)
                append(digit < 10 ? 0x30 + digit : 0x57 + digit)
                place /= base
            }
        }

        mutating func end() {
            if isCut {
                // Not in the middle of a character: its later bytes are 10xxxxxx.
                count = Self.limit - 3
                while count > 0, bytes[count] & 0xc0 == 0x80 { count -= 1 }
                isCut = false
                append(0xe2)
                append(0x80)
                append(0xa6)
            }
            bytes[count] = 0x0a
            count += 1
        }
    }
}
