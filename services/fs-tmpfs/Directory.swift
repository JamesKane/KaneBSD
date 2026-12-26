// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Maps

// A directory of `tmpfs`: its entries in a tree by the hash of their names, which is also
// the order in which `getdirentries` gives them (docs/lld/vnode-layer.md, devfs and tmpfs).
//
// An entry's place in the tree is its cookie: the hash above, and below it a number that no
// other entry of the directory gets while this one is there. So a reader that goes on from
// the cookie after the last one it saw misses nothing that stayed and sees nothing twice,
// whatever was made or removed meanwhile.

/// One name in a directory, and the file that it is of.
public struct Dirent: MapEntry, BitwiseCopyable {
    public static var longestName: Int { 255 }

    /// The number of the file.
    public let id: UInt64
    /// `VnodeKind`'s value, which never changes for a file.
    public let kind: UInt8
    private var length: UInt8 = 0
    private var bytes = InlineArray<255, UInt8>(repeating: 0)

    public init(id: UInt64, kind: UInt8, name: RawSpan) {
        self.id = id
        self.kind = kind
        rename(to: name)
    }

    public mutating func rename(to name: RawSpan) {
        precondition(name.byteCount >= 1 && name.byteCount <= Self.longestName)
        for index in 0..<name.byteCount { bytes[index] = name.load(fromByteOffset: index, as: UInt8.self) }
        length = UInt8(name.byteCount)
    }

    public var name: RawSpan {
        @_lifetime(borrow self) borrowing get { bytes.span.bytes.extracting(0..<Int(length)) }
    }

    public borrowing func isNamed(_ wanted: RawSpan) -> Bool {
        if wanted.byteCount != Int(length) { return false }
        for index in 0..<Int(length) where bytes[index] != wanted.load(fromByteOffset: index, as: UInt8.self) {
            return false
        }
        return true
    }

    // An entry has one place, so the map never splits or joins them.
    public mutating func split(after pages: UInt64) -> Dirent { panic("tmpfs: a directory entry is split") }
    public borrowing func continues(into next: borrowing Dirent, after pages: UInt64) -> Bool { false }
}

public struct Directory: ~Copyable {
    private var entries = EntryMap<Dirent>(first: 0, end: 1 << 63)
    /// The lower half of the next cookie.
    private var sequence: UInt32 = 0

    public init() {}

    public var count: Int { entries.count }

    /// Stock's: FNV-1 of 32 bits, started with the length added (`tmpfs_dirent_hash`), and
    /// 30 bits of it. Its start, `FNV1_32_INIT`, is not the one that the hash is published
    /// with.
    public static func hash(_ name: RawSpan) -> UInt32 {
        var hash: UInt32 = 33_554_467 &+ UInt32(truncatingIfNeeded: name.byteCount)
        for index in 0..<name.byteCount {
            hash = hash &* 0x0100_0193
            hash ^= UInt32(name.load(fromByteOffset: index, as: UInt8.self))
        }
        return hash & 0x3fff_ffff
    }

    /// The least cookie of a name with this hash. Every cookie is at least 2^32, so those
    /// below are free for `.` and `..`.
    private static func bucket(_ hash: UInt32) -> UInt64 { (UInt64(hash) + 1) << 32 }

    /// The first entry at or after `cookie`, with its own cookie. A copy, and not inlined: a
    /// name is 255 bytes of the stack.
    @inline(never) public borrowing func entry(atOrAfter cookie: UInt64) -> (cookie: UInt64, entry: Dirent)? {
        if cookie >= 1 << 63 { return nil }
        return entries.withEntry(atOrAfter: cookie) { pages, entry in (cookie: pages.first, entry: copy entry) }
    }

    /// The cookie of the entry with this name, and its file. Nil when there is none.
    public borrowing func find(_ name: RawSpan) -> (cookie: UInt64, id: UInt64, kind: UInt8)? {
        let first = Self.bucket(Self.hash(name))
        var cookie = first
        // The names that share the hash are next to one another.
        while true {
            var next: UInt64 = 0
            var found: (cookie: UInt64, id: UInt64, kind: UInt8)? = nil
            _ = entries.withEntry(atOrAfter: cookie) { pages, entry in
                if pages.first >> 32 != first >> 32 { return }
                next = pages.end
                if entry.isNamed(name) { found = (pages.first, entry.id, entry.kind) }
            }
            if let found { return found }
            if next == 0 { return nil }
            cookie = next
        }
    }

    /// Puts `entry` in, whose name no other entry has. Needs one spare. Returns its cookie.
    @discardableResult
    public mutating func insert(_ entry: Dirent, _ spares: inout SpareNodes<Dirent>) -> UInt64 {
        let cookie = newCookie(entry.name)
        var joined = JoinedEntries<Dirent>()
        entries.insert(entry, at: PageSpan(first: cookie, count: 1), &spares, joined: &joined)
        return cookie
    }

    /// Puts the entry that `removed` has back, under `name`. It keeps its node and stays in
    /// it, so that nothing is allocated and no copy of its name is on the stack. False when
    /// `removed` is empty.
    public mutating func insert(renaming removed: inout RemovedEntries<Dirent>, to name: RawSpan) -> Bool {
        let cookie = newCookie(name)
        var joined = JoinedEntries<Dirent>()
        return entries.insert(&removed, at: PageSpan(first: cookie, count: 1), joined: &joined) { $0.rename(to: name) }
    }

    private mutating func newCookie(_ name: RawSpan) -> UInt64 {
        let bucket = Self.bucket(Self.hash(name))
        var cookie = bucket | UInt64(sequence)
        sequence &+= 1
        // Only after 2^32 entries is one taken.
        while entries.withEntry(at: cookie, { _, _ in true }) != nil {
            cookie = bucket | UInt64(sequence)
            sequence &+= 1
        }
        return cookie
    }

    /// Takes the entry with this cookie out, to `removed`. Needs no memory. False when there
    /// is none.
    @discardableResult
    public mutating func remove(_ cookie: UInt64, into removed: inout RemovedEntries<Dirent>) -> Bool {
        entries.remove(at: cookie, into: &removed)
    }
}
