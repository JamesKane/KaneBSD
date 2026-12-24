// SPDX-License-Identifier: BSD-2-Clause
// The host's tests compile this file too, without the instructions.
#if arch(x86_64) && canImport(ArchC)
import ArchC
#endif
import KernelFoundation

/// amd64's page tables with four levels. The memory types are those of the PAT that
/// amd64_cpu_load sets: entry 0 write-back, 1 write-combining, 3 uncached.
public struct AMD64PageTable: PageTableLayout {
    private let hasGigabytePages: Bool

    /// `hasGigabytePages`: `CPUID.80000001H:EDX` bit 26.
    public init(hasGigabytePages: Bool) { self.hasGigabytePages = hasGigabytePages }

    private static var present: UInt64 { 1 << 0 }
    private static var writable: UInt64 { 1 << 1 }
    private static var user: UInt64 { 1 << 2 }
    private static var writeThrough: UInt64 { 1 << 3 }
    private static var cacheDisable: UInt64 { 1 << 4 }
    private static var accessed: UInt64 { 1 << 5 }
    private static var dirty: UInt64 { 1 << 6 }
    /// Above level 0. In a level 0 entry this is the PAT bit, which is never set.
    private static var large: UInt64 { 1 << 7 }
    private static var global: UInt64 { 1 << 8 }
    private static var noExecute: UInt64 { 1 << 63 }
    /// Bits 12 to 51.
    private static var addressBits: UInt64 { 0x000f_ffff_ffff_f000 }

    public var topLevel: Int { 3 }

    public func isLeafAllowed(at level: Int) -> Bool {
        level == 0 || level == 1 || (level == 2 && hasGigabytePages)
    }

    public func leaf(_ at: Address<Physical>, level: Int, _ access: Access, _ type: MemoryType) throws(Errno) -> PageTableEntry {
        guard isLeafAllowed(at: level), at.isAligned(to: span(at: level)),
              at.rawValue & ~Self.addressBits == 0 else { throw .EINVAL }
        var bits = at.rawValue | Self.present
        if level > 0 { bits |= Self.large }
        switch access.protection {
        case .read: bits |= Self.noExecute
        // A writable page is dirty from the start. A read-only one must not be: where
        // shadow stacks are on, that means a shadow stack.
        case .readWrite: bits |= Self.writable | Self.noExecute
        case .readExecute: break
        }
        if access.isUser {
            bits |= Self.user
        } else {
            bits |= Self.accessed
            if access.protection == .readWrite { bits |= Self.dirty }
        }
        if access.isGlobal { bits |= Self.global }
        switch type {
        case .normal: break
        case .writeCombining: bits |= Self.writeThrough
        case .device: bits |= Self.writeThrough | Self.cacheDisable
        }
        return PageTableEntry(bits: bits)
    }

    /// Lets everything through: the leaf says what is allowed. So the entry has the user
    /// bit, also in the kernel's half, where no leaf has it.
    public func table(_ at: Address<Physical>) -> PageTableEntry {
        PageTableEntry(bits: at.rawValue & Self.addressBits | Self.present | Self.writable | Self.user | Self.accessed)
    }

    public func decode(_ entry: PageTableEntry, level: Int) -> EntryKind {
        let bits = entry.bits
        guard bits & Self.present != 0 else { return .none }
        if level > 0 && (level == topLevel || bits & Self.large == 0) {
            return .table(Address(bits & Self.addressBits))
        }
        // In a large leaf, bit 12 is the PAT bit and no part of the address.
        let address = Address<Physical>(bits & Self.addressBits & ~(span(at: level) - 1))
        let protection: Access.Protection = bits & Self.writable != 0 ? .readWrite
            : bits & Self.noExecute == 0 ? .readExecute : .read
        let type: MemoryType = bits & Self.cacheDisable != 0 ? .device
            : bits & Self.writeThrough != 0 ? .writeCombining : .normal
        return .leaf(address, Access(protection, isUser: bits & Self.user != 0, isGlobal: bits & Self.global != 0), type)
    }
}

#if arch(x86_64) && canImport(ArchC)
public typealias KernelPageTable = AMD64PageTable

/// The layout for what the running CPU can do.
public func currentPageTableLayout() -> KernelPageTable {
    let hasExtended = amd64_cpuid(0x8000_0000, 0).eax >= 0x8000_0001
    return AMD64PageTable(hasGigabytePages: hasExtended && amd64_cpuid(0x8000_0001, 0).edx & 1 << 26 != 0)
}

/// After entries were made valid. x86 does not remember that one was not, so nothing is
/// left to do but to keep the compiler from moving the writes of the entries.
public func publish(_ range: PageRange) {
    amd64_compiler_barrier()
}

/// This CPU forgets what it has of these pages.
public func invalidateHere(_ range: PageRange) {
    // Past this, forgetting all is cheaper than one page at a time.
    if range.pages > 64 { return invalidateHere() }
    for page in 0..<range.pages {
        amd64_invlpg(range.start.rawValue &+ UInt64(page) * 4096)
    }
}

/// This CPU forgets everything, global entries too.
public func invalidateHere() {
    amd64_invalidate_all()
}

/// x86 has no instruction for the other CPUs: `kernel-memory` interrupts each.
public var remoteInvalidation: RemoteInvalidation { .interrupts }
#endif
