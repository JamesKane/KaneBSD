// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a mount of `tmpfs` can be told, as values. A zero limit is none, or stock's choice.
public struct Options: BitwiseCopyable, Sendable {
    /// `size`: the most bytes of data and of bookkeeping.
    public var size: UInt64 = 0
    /// `inodes`: the most files. Up to 3 is stock's choice by the size.
    public var nodes: UInt64 = 0
    /// `maxfilesize`.
    public var maxFileSize: UInt64 = 0
    /// Of the root directory: `uid`, `gid` and `mode`. Nil: those of the directory that the
    /// mount covers, or root's, and 0755.
    public var user: UInt32? = nil
    public var group: UInt32? = nil
    public var mode: UInt16? = nil
    /// For the tests: a rename notes how deep in its stack it was.
    public var measuresStack = false

    public init() {}

    /// One option by stock's name, with its value as text. `EINVAL` for a name that stock's
    /// `tmpfs` does not know, or that we do not serve, and for a value that is no number.
    public mutating func set(_ name: RawSpan, _ value: RawSpan) throws(Errno) {
        if isName(name, "size") {
            size = try Self.bytes(value)
        } else if isName(name, "inodes") {
            nodes = try Self.bytes(value)
        } else if isName(name, "maxfilesize") {
            maxFileSize = try Self.bytes(value)
        } else if isName(name, "uid") {
            user = try Self.word(value, base: 10)
        } else if isName(name, "gid") {
            group = try Self.word(value, base: 10)
        } else if isName(name, "mode") {
            let bits = try Self.word(value, base: 8)
            if bits > 0o177777 { throw .EINVAL }
            mode = UInt16(truncatingIfNeeded: bits) & 0o7777
        } else if !isName(name, "from") && !isName(name, "nonc") && !isName(name, "nomtime")
                    && !isName(name, "pgread") && !isName(name, "easize") {
            // Those are of a name cache, of mapped writes and of extended attributes.
            throw .EINVAL
        }
    }

    private func isName(_ name: RawSpan, _ expected: StaticString) -> Bool {
        let bytes = expected.bytes
        if name.byteCount != bytes.byteCount { return false }
        for index in 0..<bytes.byteCount
        where name.load(fromByteOffset: index, as: UInt8.self) != bytes.load(fromByteOffset: index, as: UInt8.self) {
            return false
        }
        return true
    }

    private static func digit(_ byte: UInt8) -> UInt64 {
        switch byte {
        case 0x30...0x39: return UInt64(byte - 0x30)
        case 0x41...0x46: return UInt64(byte - 0x41 + 10)
        case 0x61...0x66: return UInt64(byte - 0x61 + 10)
        default: return 99
        }
    }

    /// All of `text` as digits of `base`.
    private static func number(_ text: RawSpan, _ range: Range<Int>, base: UInt64) throws(Errno) -> UInt64 {
        if range.isEmpty { throw .EINVAL }
        var value: UInt64 = 0
        for index in range {
            let next = digit(text.load(fromByteOffset: index, as: UInt8.self))
            let (product, first) = value.multipliedReportingOverflow(by: base)
            let (sum, second) = product.addingReportingOverflow(next)
            if next >= base || first || second { throw .EINVAL }
            value = sum
        }
        return value
    }

    private static func word(_ text: RawSpan, base: UInt64) throws(Errno) -> UInt32 {
        let value = try number(text, 0..<text.byteCount, base: base)
        if value > UInt64(UInt32.max) { throw .EINVAL }
        return UInt32(value)
    }

    /// Stock's `vfs_getopt_size`: decimal, `0x` and hexadecimal or `0` and octal digits,
    /// and perhaps `k`, `m`, `g` or `t`.
    private static func bytes(_ text: RawSpan) throws(Errno) -> UInt64 {
        var end = text.byteCount
        var shift: UInt64 = 0
        if end > 0 {
            switch text.load(fromByteOffset: end - 1, as: UInt8.self) | 0x20 {
            case 0x6b: shift = 10
            case 0x6d: shift = 20
            case 0x67: shift = 30
            case 0x74: shift = 40
            default: break
            }
        }
        if shift != 0 { end -= 1 }
        var start = 0
        var base: UInt64 = 10
        if end >= 2 && text.load(fromByteOffset: 0, as: UInt8.self) == 0x30 {
            if text.load(fromByteOffset: 1, as: UInt8.self) | 0x20 == 0x78 {
                (start, base) = (2, 16)
            } else {
                (start, base) = (1, 8)
            }
        }
        let value = try number(text, start..<end, base: base)
        if value > UInt64.max >> shift { throw .EINVAL }
        return value << shift
    }
}
