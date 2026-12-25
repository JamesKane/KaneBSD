// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a mapping lets the CPU do. There is no way to say writable and executable.
public struct Access: Equatable, Sendable {
    public enum Protection: Sendable { case read, readWrite, readExecute }

    public let protection: Protection
    public let isUser: Bool
    /// The same in every address space, so it stays cached when that changes.
    public let isGlobal: Bool

    public init(_ protection: Protection, isUser: Bool = false, isGlobal: Bool = true) {
        self.protection = protection
        self.isUser = isUser
        self.isGlobal = isGlobal
    }
}

public enum MemoryType: Sendable {
    case normal
    /// Not cached. Writes may be joined and reordered.
    case writeCombining
    /// Not cached, and each access happens once, in order.
    case device
}

public enum EntryKind: Equatable, Sendable {
    case none
    /// No mapping, but the number of the frame that was mapped (see `kept`).
    case kept(Address<Physical>)
    case table(Address<Physical>)
    case leaf(Address<Physical>, Access, MemoryType)
}

/// One entry of a page table, as the CPU reads it.
public struct PageTableEntry: Equatable, BitwiseCopyable, Sendable {
    public let bits: UInt64
    @inline(__always) public init(bits: UInt64) { self.bits = bits }
    /// The CPU takes it for no mapping, on every ISA.
    @inline(__always) public static var none: PageTableEntry { PageTableEntry(bits: 0) }
}

/// How one ISA writes page tables. A value, since it holds what the CPU can do.
///
/// Levels count from the leaf up: level 0 has 4 KiB leaves, 1 has 2 MiB, 2 has 1 GiB. Each
/// table is one page of 512 entries.
public protocol PageTableLayout: Sendable {
    /// The root's level.
    var topLevel: Int { get }
    func isLeafAllowed(at level: Int) -> Bool
    /// `EINVAL` for an address that is not aligned to the leaf or does not fit an entry, and
    /// for a level that has no leaves. `EOPNOTSUPP` for a memory type that the CPU cannot give.
    func leaf(_ at: Address<Physical>, level: Int, _ access: Access, _ type: MemoryType) throws(Errno) -> PageTableEntry
    func table(_ at: Address<Physical>) -> PageTableEntry
    func decode(_ entry: PageTableEntry, level: Int) -> EntryKind

    // A program's half. Its pages are of 4 KiB, so these are entries of level 0.

    /// The entries of a root that are the kernel's half. Each program's root has a copy of
    /// them, and its own in the others. Empty where the kernel has a root of its own.
    var kernelRootSlots: Range<Int> { get }
    /// A program's page, which the kernel can never execute. It is *accessed*, and *dirty*
    /// if it is writable, so that hardware sets neither. The CPU may allow more than
    /// `protection`, as on stock: see `UserLeaf`. No mapping for `Protection.none`.
    /// `EINVAL` and `EOPNOTSUPP` as `leaf`.
    func userLeaf(_ at: Address<Physical>, _ protection: Protection, _ type: MemoryType) throws(Errno) -> PageTableEntry
    /// No mapping to the CPU, and yet the frame's number: what an entry is between its
    /// clearing and the end of the shoot-down. `at` is a frame that `userLeaf` takes.
    func kept(_ at: Address<Physical>) -> PageTableEntry
    /// The same page, not writable and not dirty. What is no mapping stays as it is.
    func withoutWrite(_ entry: PageTableEntry) -> PageTableEntry
    /// `entry` is empty, or was made by `userLeaf`, `kept` or `withoutWrite`.
    func decodeUser(_ entry: PageTableEntry) -> UserEntry
}

extension PageTableLayout {
    /// How much one entry at this level spans.
    @inline(__always) public func span(at level: Int) -> UInt64 { 4096 << (9 * UInt64(level)) }
    @inline(__always) public func index(of address: UInt64, at level: Int) -> Int {
        Int(truncatingIfNeeded: address >> (12 + 9 * UInt64(level))) & 511
    }
}

/// Whole pages of the kernel's half.
public struct PageRange: Equatable, Sendable {
    public let start: Address<KernelVirtual>
    public let pages: Int

    /// `start` is aligned to a page.
    public init(start: Address<KernelVirtual>, pages: Int) {
        self.start = start
        self.pages = pages
    }
}

/// How the other CPUs are made to forget a mapping.
public enum RemoteInvalidation: Sendable {
    /// `invalidateOthers` does it, and returns when it is done.
    case direct
    /// An interrupt to each, by `kernel-memory`'s protocol.
    case interrupts
}
