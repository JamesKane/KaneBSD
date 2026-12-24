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
