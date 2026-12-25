// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
#if arch(riscv64)
import ArchC
import Synchronization
#endif

/// Sv39 (privileged architecture, "Sv39"). The layout is compiled everywhere, so that the
/// host can test it.
///
/// A hart cannot say which features it has. The devicetree does, so they are plain values.
public struct RISCV64PageTable: PageTableLayout {
    /// Svpbmt: an entry can say how the memory is cached.
    public let hasSvpbmt: Bool

    @inline(__always) public init(hasSvpbmt: Bool) { self.hasSvpbmt = hasSvpbmt }

    private static var valid: UInt64 { 1 << 0 }
    private static var read: UInt64 { 1 << 1 }
    private static var write: UInt64 { 1 << 2 }
    private static var execute: UInt64 { 1 << 3 }
    private static var user: UInt64 { 1 << 4 }
    private static var global: UInt64 { 1 << 5 }
    private static var accessed: UInt64 { 1 << 6 }
    private static var dirty: UInt64 { 1 << 7 }
    /// One of the two bits that hardware leaves to software. Without Svpbmt a device's entry
    /// is like any other to the hart, and this is what `decode` knows it by.
    private static var softwareDevice: UInt64 { 1 << 8 }
    /// The other software bit. In an entry that is not valid, the hart ignores every bit.
    /// This says that the page number is a frame's that was mapped. No leaf has it.
    private static var keptFrame: UInt64 { 1 << 9 }
    /// Svpbmt's memory types, bits 62:61.
    private static var nonCached: UInt64 { 1 << 61 }
    private static var io: UInt64 { 2 << 61 }
    /// The page number is bits 53:10.
    private static var pageNumbers: UInt64 { 1 << 44 }

    public var topLevel: Int { 2 }

    public func isLeafAllowed(at level: Int) -> Bool { level >= 0 && level <= 2 }

    public func leaf(_ at: Address<Physical>, level: Int, _ access: Access, _ type: MemoryType) throws(Errno) -> PageTableEntry {
        guard isLeafAllowed(at: level), at.rawValue >> 56 == 0, at.isAligned(to: span(at: level)) else { throw .EINVAL }
        // Accessed and dirty in advance: a hart may fault on a clear one instead of setting it.
        var bits = (at.rawValue >> 12) << 10 | Self.valid | Self.accessed | Self.dirty
        switch access.protection {
        case .read: bits |= Self.read
        case .readWrite: bits |= Self.read | Self.write
        case .readExecute: bits |= Self.read | Self.execute
        }
        if access.isUser { bits |= Self.user }
        if access.isGlobal { bits |= Self.global }
        bits |= try typeBits(type)
        return PageTableEntry(bits: bits)
    }

    private func typeBits(_ type: MemoryType) throws(Errno) -> UInt64 {
        switch type {
        case .normal: return 0
        case .writeCombining:
            guard hasSvpbmt else { throw .EOPNOTSUPP }
            return Self.nonCached
        case .device: return hasSvpbmt ? Self.io : Self.softwareDevice
        }
    }

    private func type(of bits: UInt64) -> MemoryType {
        if hasSvpbmt {
            bits & Self.nonCached != 0 ? .writeCombining : bits & Self.io != 0 ? .device : .normal
        } else {
            bits & Self.softwareDevice != 0 ? .device : .normal
        }
    }

    private func address(of bits: UInt64) -> Address<Physical> {
        Address((bits >> 10 & (Self.pageNumbers - 1)) << 12)
    }

    /// `at` is aligned to a page.
    public func table(_ at: Address<Physical>) -> PageTableEntry {
        PageTableEntry(bits: (at.rawValue >> 12) << 10 | Self.valid)
    }

    public func decode(_ entry: PageTableEntry, level: Int) -> EntryKind {
        let bits = entry.bits
        let address = address(of: bits)
        guard bits & Self.valid != 0 else { return bits & Self.keptFrame != 0 ? .kept(address) : .none }
        // No right to read, write or execute: the next level's table. There is none below level 0.
        if bits & (Self.read | Self.write | Self.execute) == 0 { return level > 0 ? .table(address) : .none }
        let protection: Access.Protection = bits & Self.write != 0 ? .readWrite
            : bits & Self.execute != 0 ? .readExecute : .read
        let access = Access(protection, isUser: bits & Self.user != 0, isGlobal: bits & Self.global != 0)
        return .leaf(address, access, type(of: bits))
    }

    public var kernelRootSlots: Range<Int> { 256..<512 }

    /// The hart never executes a page with U in supervisor mode.
    public func userLeaf(_ at: Address<Physical>, _ protection: Protection,
                         _ type: MemoryType) throws(Errno) -> PageTableEntry {
        guard at.rawValue >> 56 == 0, at.isAligned(to: 4096) else { throw .EINVAL }
        if protection == .none { return .none }
        // Read always: W without R is reserved, and stock reads what only executes.
        var bits = (at.rawValue >> 12) << 10 | Self.valid | Self.read | Self.user | Self.accessed
        if protection.contains(.write) { bits |= Self.write | Self.dirty }
        if protection.contains(.execute) { bits |= Self.execute }
        return PageTableEntry(bits: bits | (try typeBits(type)))
    }

    public func kept(_ at: Address<Physical>) -> PageTableEntry {
        precondition(at.rawValue >> 56 == 0 && at.isAligned(to: 4096))
        return PageTableEntry(bits: (at.rawValue >> 12) << 10 | Self.keptFrame)
    }

    public func withoutWrite(_ entry: PageTableEntry) -> PageTableEntry {
        guard entry.bits & Self.valid != 0 else { return entry }
        return PageTableEntry(bits: entry.bits & ~(Self.write | Self.dirty))
    }

    public func decodeUser(_ entry: PageTableEntry) -> UserEntry {
        let bits = entry.bits
        guard bits & Self.valid != 0 else { return bits & Self.keptFrame != 0 ? .kept(address(of: bits)) : .none }
        var protection = Protection.read
        if bits & Self.write != 0 { protection = protection.union(.write) }
        if bits & Self.execute != 0 { protection = protection.union(.execute) }
        return .page(UserLeaf(address(of: bits), protection, isDirty: bits & Self.dirty != 0, type(of: bits)))
    }
}

/// SBI names harts by a mask of 64 bits from a base, and hart ids are neither dense nor
/// small. Calls `body` with such pairs, which between them name each CPU of `cpus` once.
public func forEachHartMask(_ cpus: CpuSet, hart: (UInt32) -> UInt64, _ body: (_ mask: UInt64, _ base: UInt64) -> Void) {
    var left = cpus
    while !left.isEmpty {
        var base = UInt64.max
        left.forEach { base = min(base, hart($0)) }
        var mask: UInt64 = 0
        var rest = left
        left.forEach { cpu in
            let offset = hart(cpu) &- base
            if offset < 64 {
                mask |= 1 << offset
                rest.remove(cpu)
            }
        }
        body(mask, base)
        left = rest
    }
}

#if arch(riscv64)
public typealias KernelPageTable = RISCV64PageTable

/// The layout for this machine. A hart cannot say what it has: whoever has read the
/// devicetree passes it. Without it the layout uses nothing that a hart may lack.
public func currentPageTableLayout(hasSvpbmt: Bool = false) -> KernelPageTable {
    KernelPageTable(hasSvpbmt: hasSvpbmt)
}

/// The harts that `publish` must fence, by our numbers. A word each, so that one can be
/// added while others read.
private let fenced0 = Atomic<UInt64>(0)
private let fenced1 = Atomic<UInt64>(0)
private let fenced2 = Atomic<UInt64>(0)
private let fenced3 = Atomic<UInt64>(0)

/// Adds this hart to those that `publish` fences. It does so itself, on the way to being
/// *on*, after `setHardwareId` and before it relies on any mapping that is made from then on.
///
/// Either a publisher sees the bit, and fences this hart, or this hart's own fence here
/// comes after the publisher's entry was written. QEMU does not check the fences.
public func fenceThisCpuOnPublish<C: StaysPut & ~Copyable>(_ context: inout C) {
    let cpu = cpuId(&context)
    let bit: UInt64 = 1 << UInt64(cpu & 63)
    switch cpu >> 6 {
    case 0: fenced0.bitwiseOr(bit, ordering: .sequentiallyConsistent)
    case 1: fenced1.bitwiseOr(bit, ordering: .sequentiallyConsistent)
    case 2: fenced2.bitwiseOr(bit, ordering: .sequentiallyConsistent)
    default: fenced3.bitwiseOr(bit, ordering: .sequentiallyConsistent)
    }
    riscv_fence()
    riscv_sfence_vma_all()
}

private func cpusToFence() -> CpuSet {
    var words = InlineArray<4, UInt64>(repeating: 0)
    words[0] = fenced0.load(ordering: .sequentiallyConsistent)
    words[1] = fenced1.load(ordering: .sequentiallyConsistent)
    words[2] = fenced2.load(ordering: .sequentiallyConsistent)
    words[3] = fenced3.load(ordering: .sequentiallyConsistent)
    return CpuSet(words: words)
}

/// Above this many pages one fence of everything costs less than one for each.
private var fenceEverythingAbove: Int { 64 }

/// After making entries valid. A hart may remember that there was none, also for a table on
/// the way, which a fence of one address does not cover. So everything is fenced, on this
/// hart and on the others that are on.
public func publish(_ range: PageRange) {
    riscv_sfence_vma_all()
    // Before the set is read: see `fenceThisCpuOnPublish`.
    riscv_fence()
    // Also this hart, if it is in the set: the thread may have moved since the fence above.
    fenceRemote(0, .max, cpusToFence())
}

/// This hart only. For leaf entries that changed: tables of the kernel's half are never freed.
public func invalidateHere(_ range: PageRange) {
    guard range.pages <= fenceEverythingAbove else { return riscv_sfence_vma_all() }
    for page in 0..<range.pages { riscv_sfence_vma_page(range.start.rawValue &+ UInt64(page) &* 4096) }
}

/// This hart, everything, global entries too.
public func invalidateHere() {
    riscv_sfence_vma_all()
}

/// This hart forgets a program's page: after its entry changed, after a fault for rights
/// that the entry already has, and after a fault where there was no entry.
///
/// It forgets all of ASID 0 that is not global, as stock's `pmap_fault` does: a fence of one
/// address orders only that page's leaf, and a new entry may have come with a new table,
/// which the hart may remember as missing.
public func invalidateHere(page: Address<UserVirtual>) {
    riscv_sfence_vma_user()
}

/// This hart forgets all that it has of programs. M2 gives them all ASID 0, and a fence that
/// names an ASID leaves the global entries, which are the kernel's. It also orders this
/// hart's writes of entries before the walks that follow.
public func invalidateUserHere() {
    riscv_sfence_vma_user()
}

/// This hart forgets `pages` pages of a program's, from `start`, after their leaf entries
/// changed. A fence of one address is enough for a leaf: no table has been added or freed.
public func invalidateUserHere(_ start: Address<UserVirtual>, pages: Int) {
    for page in 0..<pages { riscv_sfence_vma_page(start.rawValue &+ UInt64(page) &* 4096) }
}

/// The harts of `cpus` do the same before this returns, or with no pages forget everything.
/// By SBI's remote_sfence_vma.
public func invalidateUserOthers(_ start: Address<UserVirtual>, pages: Int, _ cpus: CpuSet) {
    // The changed entries are written before any hart is told. QEMU does not check this.
    riscv_fence()
    if pages == 0 {
        fenceRemote(0, .max, cpus)
    } else {
        fenceRemote(start.rawValue, UInt64(pages) * 4096, cpus)
    }
}

/// Nobody asks: SBI's call needs no request that another hart would look at.
public func hasUserRoot(_ root: Address<Physical>) -> Bool { true }

/// This hart goes on with a program's root, whose kernel half is a copy of the kernel's
/// (`kernelRootSlots`), and forgets the programs' translations that it had: a write of satp
/// does neither by itself. Interrupts are masked.
public func loadUserRoot(_ root: Address<Physical>) {
    riscv_write_satp(UInt64(RISCV_SATP_SV39) | root.rawValue >> 12)
    riscv_sfence_vma_user()
}

/// Back to the kernel's root, which is `kernelRoot`.
public func loadKernelRoot(_ kernelRoot: Address<Physical>) {
    loadUserRoot(kernelRoot)
}

/// Before the first executable mapping of a frame, after its last write. Returns when every
/// hart that is on has done a `fence.i`, by SBI's remote_fence_i.
///
/// Not a `fence.i` at each switch to a program instead: a thread of the same program that
/// runs on another hart may run the page without switching and without a fault. A hart that
/// starts later does a `fence.i` first (start.S). QEMU shows none of it when it is missing.
public func syncInstructionCache(_ frame: Address<Physical>) {
    // The bytes are written before any hart is told.
    riscv_fence()
    riscv_fence_i()
    forEachHartMask(cpusToFence(), hart: { hardwareId(of: $0).rawValue }) { mask, base in
        let result = riscv_sbi(0x52464E43, 0, UInt(mask), UInt(base), 0, 0)
        // Going on would leave a hart with old instructions.
        if result.error != 0 { panic("remote fence.i failed, SBI error \(result.error)") }
    }
}

public var remoteInvalidation: RemoteInvalidation { .direct }

/// The harts of `cpus` forget the range before this returns.
public func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {
    // The changed entries are written before any hart is told. QEMU does not check this.
    riscv_fence()
    if range.pages <= fenceEverythingAbove {
        fenceRemote(range.start.rawValue, UInt64(range.pages) * 4096, cpus)
    } else {
        fenceRemote(0, .max, cpus)
    }
}

/// SBI's remote_sfence_vma. A start of 0 with a size of all ones is everything.
private func fenceRemote(_ start: UInt64, _ size: UInt64, _ cpus: CpuSet) {
    forEachHartMask(cpus, hart: { hardwareId(of: $0).rawValue }) { mask, base in
        let result = riscv_sbi(0x52464E43, 1, UInt(mask), UInt(base), UInt(start), UInt(size))
        // Going on would leave a hart with a mapping that is gone.
        if result.error != 0 { panic("remote fence failed, SBI error \(result.error)") }
    }
}
#endif
