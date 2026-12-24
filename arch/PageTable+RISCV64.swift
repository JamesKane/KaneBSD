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
        switch type {
        case .normal: break
        case .writeCombining:
            guard hasSvpbmt else { throw .EOPNOTSUPP }
            bits |= Self.nonCached
        case .device: bits |= hasSvpbmt ? Self.io : Self.softwareDevice
        }
        return PageTableEntry(bits: bits)
    }

    /// `at` is aligned to a page.
    public func table(_ at: Address<Physical>) -> PageTableEntry {
        PageTableEntry(bits: (at.rawValue >> 12) << 10 | Self.valid)
    }

    public func decode(_ entry: PageTableEntry, level: Int) -> EntryKind {
        let bits = entry.bits
        guard bits & Self.valid != 0 else { return .none }
        let address = Address<Physical>((bits >> 10 & (Self.pageNumbers - 1)) << 12)
        // No right to read, write or execute: the next level's table. There is none below level 0.
        if bits & (Self.read | Self.write | Self.execute) == 0 { return level > 0 ? .table(address) : .none }
        let protection: Access.Protection = bits & Self.write != 0 ? .readWrite
            : bits & Self.execute != 0 ? .readExecute : .read
        let access = Access(protection, isUser: bits & Self.user != 0, isGlobal: bits & Self.global != 0)
        let type: MemoryType = if hasSvpbmt {
            bits & Self.nonCached != 0 ? .writeCombining : bits & Self.io != 0 ? .device : .normal
        } else {
            bits & Self.softwareDevice != 0 ? .device : .normal
        }
        return .leaf(address, access, type)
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
