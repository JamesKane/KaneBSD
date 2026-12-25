// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Where `readDirectory` puts what it finds: a buffer of the kernel, one record behind the
/// other. L6 makes stock's `struct dirent` of them.
public struct DirectoryEntries: ~Copyable, ~Escapable {
    /// Before each name: the number, the cookie, the kind and the length.
    static var headBytes: Int { 18 }

    private var bytes: MutableRawSpan
    public private(set) var used = 0
    /// What stock's records of these names would take, which is what bounds a call.
    public private(set) var stockBytes = 0
    private let stockLimit: Int

    /// `stockLimit` is the size of the program's buffer.
    @_lifetime(copy bytes)
    public init(_ bytes: consuming MutableRawSpan, stockLimit: Int) {
        self.bytes = bytes
        self.stockLimit = stockLimit
    }

    /// The bytes of stock's record: a head of 24, the name and a zero, rounded up to 8.
    public static func stockBytes(name: Int) -> Int { (24 + name + 1 + 7) & ~7 }

    /// False when there is no room, and then the filesystem stops. `next` is where a later
    /// call goes on after this entry; it stays good while others are removed.
    public mutating func add(_ name: RawSpan, id: UInt64, _ kind: VnodeKind, next: UInt64) -> Bool {
        let size = Self.headBytes + name.byteCount, stock = Self.stockBytes(name: name.byteCount)
        precondition(name.byteCount >= 1 && name.byteCount <= Name.longest)
        if used + size > bytes.byteCount || stockBytes + stock > stockLimit { return false }
        bytes.storeBytes(of: id, toByteOffset: used, as: UInt64.self)
        bytes.storeBytes(of: next, toByteOffset: used + 8, as: UInt64.self)
        bytes.storeBytes(of: kind.rawValue, toByteOffset: used + 16, as: UInt8.self)
        bytes.storeBytes(of: UInt8(name.byteCount), toByteOffset: used + 17, as: UInt8.self)
        for index in 0..<name.byteCount {
            bytes.storeBytes(of: name.byte(index), toByteOffset: used + Self.headBytes + index, as: UInt8.self)
        }
        used += size
        stockBytes += stock
        return true
    }

    /// Each record that was added, in order.
    public static func forEach<E: Error>(
        in bytes: RawSpan, _ body: (_ name: RawSpan, _ id: UInt64, VnodeKind, _ next: UInt64) throws(E) -> Void
    ) throws(E) {
        var at = 0
        while at < bytes.byteCount {
            let count = Int(bytes.byte(at + 17))
            guard let kind = VnodeKind(rawValue: bytes.byte(at + 16)) else { panic("a directory entry of no kind") }
            let name = bytes.extracting(at + headBytes..<at + headBytes + count)
            try body(name, bytes.word(at), kind,
                     bytes.word(at + 8))
            at += headBytes + count
        }
    }
}
