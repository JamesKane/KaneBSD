// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// arm64's tables with 4 KiB pages: the VMSAv8-64 descriptors of the Arm manual, D8.
/// The same for EL1 and, with VHE, for EL2.
public struct ARM64PageTable: PageTableLayout {
    // MAIR's indexes, as in arm64.h. The kernel's test compares the two.
    public static var deviceIndex: UInt64 { 0 }
    public static var normalIndex: UInt64 { 1 }
    public static var nonCachedIndex: UInt64 { 2 }

    private static var valid: UInt64 { 1 }
    /// At level 0 a page, above it a table. Clear in a block.
    private static var tableOrPage: UInt64 { 1 << 1 }
    /// AP[1] and AP[2].
    private static var userBit: UInt64 { 1 << 6 }
    private static var readOnly: UInt64 { 1 << 7 }
    private static var innerShareable: UInt64 { 3 << 8 }
    private static var accessed: UInt64 { 1 << 10 }
    private static var notGlobal: UInt64 { 1 << 11 }
    private static var neverPrivileged: UInt64 { 1 << 53 }
    private static var neverUser: UInt64 { 1 << 54 }
    /// One of the bits that hardware leaves to software. An invalid descriptor is ignored as
    /// a whole. This says that the address is a frame's that was mapped. No leaf has it.
    private static var keptFrame: UInt64 { 1 << 55 }
    private static var addressBits: UInt64 { 0x0000_ffff_ffff_f000 }

    private let addressLimit: UInt64

    /// `physicalAddressBits` is what ID_AA64MMFR0_EL1 says. More than 48 are not used.
    public init(physicalAddressBits: Int) {
        addressLimit = 1 << UInt64(min(max(physicalAddressBits, 32), 48))
    }

    public var topLevel: Int { 3 }

    public func isLeafAllowed(at level: Int) -> Bool { level >= 0 && level <= 2 }

    public func leaf(_ at: Address<Physical>, level: Int, _ access: Access,
                     _ type: MemoryType) throws(Errno) -> PageTableEntry {
        guard isLeafAllowed(at: level), at.isAligned(to: span(at: level)), at.rawValue < addressLimit else { throw .EINVAL }
        let index = index(of: type)
        // Shareability counts for normal memory only, and is harmless elsewhere.
        var bits = at.rawValue | Self.valid | Self.accessed | Self.innerShareable | index << 2
        if level == 0 { bits |= Self.tableOrPage }
        if !access.isGlobal { bits |= Self.notGlobal }
        if access.isUser { bits |= Self.userBit }
        if access.protection != .readWrite { bits |= Self.readOnly }
        // Only the one side that the mapping is for may execute it, and never if writable.
        if access.protection != .readExecute {
            bits |= Self.neverPrivileged | Self.neverUser
        } else {
            bits |= access.isUser ? Self.neverPrivileged : Self.neverUser
        }
        return PageTableEntry(bits: bits)
    }

    private func index(of type: MemoryType) -> UInt64 {
        switch type {
        case .normal: Self.normalIndex
        case .writeCombining: Self.nonCachedIndex
        case .device: Self.deviceIndex
        }
    }

    private func type(of bits: UInt64) -> MemoryType {
        switch bits >> 2 & 7 {
        case Self.normalIndex: .normal
        case Self.nonCachedIndex: .writeCombining
        default: .device
        }
    }

    public func table(_ at: Address<Physical>) -> PageTableEntry {
        PageTableEntry(bits: at.rawValue & Self.addressBits | Self.tableOrPage | Self.valid)
    }

    public func decode(_ entry: PageTableEntry, level: Int) -> EntryKind {
        let bits = entry.bits
        guard bits & Self.valid != 0 else {
            return bits & Self.keptFrame != 0 ? .kept(Address(bits & Self.addressBits)) : .none
        }
        if level > 0, bits & Self.tableOrPage != 0 { return .table(Address(bits & Self.addressBits)) }
        // At level 0 the other form is reserved, and above level 2 there are no blocks.
        guard level == 0 ? bits & Self.tableOrPage != 0 : isLeafAllowed(at: level) else { return .none }
        let isUser = bits & Self.userBit != 0
        let never = isUser ? Self.neverUser : Self.neverPrivileged
        let protection: Access.Protection = bits & Self.readOnly == 0 ? .readWrite
            : bits & never != 0 ? .read : .readExecute
        return .leaf(Address(bits & Self.addressBits & ~(span(at: level) - 1)),
                     Access(protection, isUser: isUser, isGlobal: bits & Self.notGlobal == 0), type(of: bits))
    }

    /// TTBR0 has the program's root, and TTBR1 the kernel's.
    public var kernelRootSlots: Range<Int> { 0..<0 }

    public func userLeaf(_ at: Address<Physical>, _ protection: Protection,
                         _ type: MemoryType) throws(Errno) -> PageTableEntry {
        guard at.isAligned(to: 4096), at.rawValue < addressLimit else { throw .EINVAL }
        if protection == .none { return .none }
        var bits = at.rawValue | Self.valid | Self.tableOrPage | Self.userBit | Self.innerShareable | Self.accessed
            | Self.notGlobal | Self.neverPrivileged | index(of: type) << 2
        if !protection.contains(.write) { bits |= Self.readOnly }
        if !protection.contains(.execute) { bits |= Self.neverUser }
        return PageTableEntry(bits: bits)
    }

    public func kept(_ at: Address<Physical>) -> PageTableEntry {
        precondition(at.isAligned(to: 4096) && at.rawValue < addressLimit)
        return PageTableEntry(bits: at.rawValue | Self.keptFrame)
    }

    public func withoutWrite(_ entry: PageTableEntry) -> PageTableEntry {
        guard entry.bits & Self.valid != 0 else { return entry }
        return PageTableEntry(bits: entry.bits | Self.readOnly)
    }

    /// There is no bit for *dirty* without FEAT_HAFDBS's DBM: a writable page counts.
    public func decodeUser(_ entry: PageTableEntry) -> UserEntry {
        let bits = entry.bits, address = Address<Physical>(bits & Self.addressBits)
        guard bits & Self.valid != 0 else { return bits & Self.keptFrame != 0 ? .kept(address) : .none }
        let isWritable = bits & Self.readOnly == 0
        var protection = Protection.read
        if isWritable { protection = protection.union(.write) }
        if bits & Self.neverUser == 0 { protection = protection.union(.execute) }
        return .page(UserLeaf(address, protection, isDirty: isWritable, type(of: bits)))
    }
}

/// What CTR_EL0 says about keeping instructions and data in step.
public struct ARM64CacheType: Equatable, Sendable {
    /// The smallest lines of any data and instruction cache, in bytes.
    public let dataLine: UInt64
    public let instructionLine: UInt64
    /// IDC: data need not be cleaned for instructions to see it.
    public let skipsDataClean: Bool
    /// DIC: the instruction cache need not be invalidated.
    public let skipsInstructionInvalidate: Bool
    /// The instruction cache is tagged by physical address, so one address reaches a line.
    public let isPhysicallyTagged: Bool

    public init(_ ctr: UInt64) {
        dataLine = 4 << (ctr >> 16 & 0xf)
        instructionLine = 4 << (ctr & 0xf)
        skipsDataClean = ctr & 1 << 28 != 0
        skipsInstructionInvalidate = ctr & 1 << 29 != 0
        isPhysicallyTagged = ctr >> 14 & 3 == 3
    }
}

#if arch(arm64) && hasFeature(Embedded)
import ArchC

public typealias KernelPageTable = ARM64PageTable

/// The layout with what the running CPU can do.
public func currentPageTableLayout() -> KernelPageTable {
    // ID_AA64MMFR0_EL1.PARange.
    let bits = switch arm64_memory_features() & 0xf {
    case 0: 32
    case 1: 36
    case 2: 40
    case 3: 42
    case 4: 44
    default: 48
    }
    return ARM64PageTable(physicalAddressBits: bits)
}

/// After entries were made valid: the walker sees them.
@inline(__always) public func publish(_ range: PageRange) {
    arm64_dsb_ishst()
    arm64_isb()
}

/// Above this many pages, forgetting everything is cheaper.
private var pageByPageLimit: Int { 256 }

private func operand(_ range: PageRange, _ page: Int) -> UInt64 {
    (range.start.rawValue >> 12 &+ UInt64(page)) & (1 << 44 - 1)
}

public func invalidateHere(_ range: PageRange) {
    arm64_dsb_nshst()
    if range.pages > pageByPageLimit {
        arm64_tlbi_all_here()
    } else {
        for page in 0..<range.pages { arm64_tlbi_page_here(operand(range, page)) }
    }
    arm64_dsb_nsh()
    arm64_isb()
}

public func invalidateHere() {
    arm64_dsb_nshst()
    arm64_tlbi_all_here()
    arm64_dsb_nsh()
    arm64_isb()
}

/// This CPU forgets a program's page: after its entry changed, and after a fault for rights
/// that the entry already has. The walk's caches go too.
///
/// `dsb nshst`: the walker sees the entry before the old one is dropped. `dsb nsh`: the drop
/// is done. `isb`: what follows is translated anew. Only this CPU: no `is`.
public func invalidateHere(page: Address<UserVirtual>) {
    arm64_dsb_nshst()
    arm64_tlbi_page_here(page.rawValue >> 12 & (1 << 44 - 1))
    arm64_dsb_nsh()
    arm64_isb()
}

/// This CPU forgets all that it has of programs: every entry of ASID 0 that is not global,
/// which M2 uses for all of them. The kernel's are global and stay. Barriers as above.
public func invalidateUserHere() {
    arm64_dsb_nshst()
    arm64_tlbi_user_here()
    arm64_dsb_nsh()
    arm64_isb()
}

/// This CPU forgets `pages` pages of a program's, from `start`, after their entries changed.
/// Barriers as in `invalidateHere(page:)`.
public func invalidateUserHere(_ start: Address<UserVirtual>, pages: Int) {
    arm64_dsb_nshst()
    for page in 0..<pages { arm64_tlbi_page_here(userOperand(start, page)) }
    arm64_dsb_nsh()
    arm64_isb()
}

private func userOperand(_ start: Address<UserVirtual>, _ page: Int) -> UInt64 {
    (start.rawValue >> 12 &+ UInt64(page)) & (1 << 44 - 1)
}

/// The same on every CPU, since the instruction is broadcast: `cpus` is not needed. No pages
/// means all that programs have, of ASID 0. `dsb ishst`: every walker sees the changed
/// entries before the drop. `dsb ish`: the drop is done, and so is each access that used
/// what was dropped. QEMU does not check these.
public func invalidateUserOthers(_ start: Address<UserVirtual>, pages: Int, _ cpus: CpuSet) {
    arm64_dsb_ishst()
    if pages == 0 {
        arm64_tlbi_user_shared()
    } else {
        for page in 0..<pages { arm64_tlbi_page_shared(userOperand(start, page)) }
    }
    arm64_dsb_ish()
    arm64_isb()
}

/// Nobody asks: a broadcast needs no request that another CPU would look at.
public func hasUserRoot(_ root: Address<Physical>) -> Bool { true }

/// This CPU goes on with a program's root in TTBR0, and forgets the programs' translations
/// that it had. Interrupts are masked.
///
/// By way of the empty table: with one ASID, what is left of the old root must be gone
/// before the walker can add from the new one (break before make). `arm64_set_user_root`
/// has a `dsb ishst` first, so that the walker sees the tables, and an `isb` after.
public func loadUserRoot(_ root: Address<Physical>) {
    arm64_set_user_root(arm64_empty_root())
    invalidateUserHere()
    arm64_set_user_root(root.rawValue)
}

/// Back to what TTBR0 has after boot, an empty table. So the kernel's half, in TTBR1, is all
/// that is mapped. Not TCR_EL1.EPD0: that is a second state to keep, and a read and write of
/// TCR at each switch, where this is one register, as the boot code leaves it.
public func loadKernelRoot(_ kernelRoot: Address<Physical>) {
    arm64_set_user_root(arm64_empty_root())
    invalidateUserHere()
}

/// Before the first executable mapping of a frame, after its last write. All CPUs see to it:
/// the maintenance is broadcast. A CPU that then runs the page has come from an exception,
/// which drops what it fetched ahead.
///
/// Data is cleaned to the point of unification (`dc cvau`) and the `dsb ish` waits for that,
/// so that the instruction side reads the new bytes. Then old instructions go (`ic`), the
/// second `dsb ish` waits for that on every CPU, and the `isb` for this one's pipeline.
/// QEMU shows none of it when it is missing.
public func syncInstructionCache(_ frame: Address<Physical>) {
    let cache = ARM64CacheType(arm64_cache_type())
    let start = directMapped(frame).rawValue
    if !cache.skipsDataClean {
        for offset in stride(from: 0, to: 4096 as UInt64, by: Int(cache.dataLine)) { arm64_dc_cvau(start + offset) }
    }
    arm64_dsb_ish()
    if !cache.skipsInstructionInvalidate {
        if cache.isPhysicallyTagged {
            for offset in stride(from: 0, to: 4096 as UInt64, by: Int(cache.instructionLine)) {
                arm64_ic_ivau(start + offset)
            }
        } else {
            // The program's address is another, which a line may be tagged by.
            arm64_ic_all_shared()
        }
        arm64_dsb_ish()
    }
    arm64_isb()
}

public var remoteInvalidation: RemoteInvalidation { .direct }

/// The instruction is broadcast, so `cpus` is not needed. This CPU is included.
public func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {
    arm64_dsb_ishst()
    if range.pages > pageByPageLimit {
        arm64_tlbi_all_shared()
    } else {
        for page in 0..<range.pages { arm64_tlbi_page_shared(operand(range, page)) }
    }
    arm64_dsb_ish()
    arm64_isb()
}
#endif
