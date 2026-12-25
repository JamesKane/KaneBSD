// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// One name in a directory: 1 to 255 bytes, without a slash or a zero. Whoever made it has
/// looked. It borrows the path that it is a part of.
public struct Name: ~Escapable {
    public static var longest: Int { 255 }

    public let bytes: RawSpan

    @_lifetime(copy bytes)
    init(checked bytes: RawSpan) {
        precondition(bytes.byteCount >= 1 && bytes.byteCount <= Self.longest)
        self.bytes = bytes
    }

    /// `ENAMETOOLONG`, as stock, for more than 255 bytes. `ENOENT` for none.
    @_lifetime(copy bytes)
    public init(_ bytes: RawSpan) throws(Errno) {
        if bytes.byteCount == 0 { throw .ENOENT }
        if bytes.byteCount > Self.longest { throw .ENAMETOOLONG }
        self.init(checked: bytes)
    }

    public var count: Int { bytes.byteCount }
    public subscript(index: Int) -> UInt8 { bytes.byte(index) }

    /// `.`, which nobody asks a filesystem for.
    public var isItself: Bool { count == 1 && self[0] == 0x2e }
    /// `..`
    public var isParent: Bool { count == 2 && self[0] == 0x2e && self[1] == 0x2e }

    public func equals(_ other: RawSpan) -> Bool {
        if other.byteCount != count { return false }
        for index in 0..<count where self[index] != other.byte(index) { return false }
        return true
    }
}

extension RawSpan {
    /// A byte, with the check of the bounds.
    func byte(_ index: Int) -> UInt8 { load(fromByteOffset: index, as: UInt8.self) }

    /// Eight bytes from anywhere, in the order in which `storeBytes` writes them.
    func word(_ index: Int) -> UInt64 {
        var value: UInt64 = 0
        for offset in 0..<8 { value |= UInt64(byte(index + offset)) << UInt64(8 * offset) }
        return value
    }
}
