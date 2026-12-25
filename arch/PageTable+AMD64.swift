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
    /// In an entry that is not present, the CPU ignores every other bit. This one says that
    /// the address is a frame's that was mapped. No leaf has it.
    private static var keptFrame: UInt64 { 1 << 9 }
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
        return PageTableEntry(bits: bits | typeBits(type))
    }

    private func typeBits(_ type: MemoryType) -> UInt64 {
        switch type {
        case .normal: 0
        case .writeCombining: Self.writeThrough
        case .device: Self.writeThrough | Self.cacheDisable
        }
    }

    private func type(of bits: UInt64) -> MemoryType {
        bits & Self.cacheDisable != 0 ? .device : bits & Self.writeThrough != 0 ? .writeCombining : .normal
    }

    /// Lets everything through: the leaf says what is allowed. So the entry has the user
    /// bit, also in the kernel's half, where no leaf has it.
    public func table(_ at: Address<Physical>) -> PageTableEntry {
        PageTableEntry(bits: at.rawValue & Self.addressBits | Self.present | Self.writable | Self.user | Self.accessed)
    }

    public func decode(_ entry: PageTableEntry, level: Int) -> EntryKind {
        let bits = entry.bits
        guard bits & Self.present != 0 else {
            return bits & Self.keptFrame != 0 ? .kept(Address(bits & Self.addressBits)) : .none
        }
        if level > 0 && (level == topLevel || bits & Self.large == 0) {
            return .table(Address(bits & Self.addressBits))
        }
        // In a large leaf, bit 12 is the PAT bit and no part of the address.
        let address = Address<Physical>(bits & Self.addressBits & ~(span(at: level) - 1))
        let protection: Access.Protection = bits & Self.writable != 0 ? .readWrite
            : bits & Self.noExecute == 0 ? .readExecute : .read
        return .leaf(address, Access(protection, isUser: bits & Self.user != 0, isGlobal: bits & Self.global != 0),
                     type(of: bits))
    }

    public var kernelRootSlots: Range<Int> { 256..<512 }

    /// Only CR4.SMEP keeps the kernel from executing a program's page: no bit of an entry does.
    public func userLeaf(_ at: Address<Physical>, _ protection: Protection,
                         _ type: MemoryType) throws(Errno) -> PageTableEntry {
        guard at.isAligned(to: 4096), at.rawValue & ~Self.addressBits == 0 else { throw .EINVAL }
        if protection == .none { return .none }
        var bits = at.rawValue | Self.present | Self.user | Self.accessed | typeBits(type)
        if protection.contains(.write) { bits |= Self.writable | Self.dirty }
        if !protection.contains(.execute) { bits |= Self.noExecute }
        return PageTableEntry(bits: bits)
    }

    public func kept(_ at: Address<Physical>) -> PageTableEntry {
        precondition(at.isAligned(to: 4096) && at.rawValue & ~Self.addressBits == 0)
        return PageTableEntry(bits: at.rawValue | Self.keptFrame)
    }

    /// Dirty goes too: read-only and dirty is a shadow stack's page, where they are on.
    public func withoutWrite(_ entry: PageTableEntry) -> PageTableEntry {
        guard entry.bits & Self.present != 0 else { return entry }
        return PageTableEntry(bits: entry.bits & ~(Self.writable | Self.dirty))
    }

    public func decodeUser(_ entry: PageTableEntry) -> UserEntry {
        let bits = entry.bits, address = Address<Physical>(bits & Self.addressBits)
        guard bits & Self.present != 0 else { return bits & Self.keptFrame != 0 ? .kept(address) : .none }
        var protection = Protection.read
        if bits & Self.writable != 0 { protection = protection.union(.write) }
        if bits & Self.noExecute == 0 { protection = protection.union(.execute) }
        return .page(UserLeaf(address, protection, isDirty: bits & Self.dirty != 0, type(of: bits)))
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

/// This CPU forgets a program's page: after its entry changed, and after a fault for rights
/// that the entry already has. It forgets the walk's caches too.
public func invalidateHere(page: Address<UserVirtual>) {
    amd64_invlpg(page.rawValue)
}

/// This CPU forgets all that it has of programs, and keeps the kernel's global entries:
/// a load of CR3 does just that while CR4.PGE is set, as it is (amd64.h). Without PGE it
/// would forget the kernel's too, which is only slower.
public func invalidateUserHere() {
    amd64_write_cr3(cpu_read_cr3())
}

/// This CPU forgets `pages` pages of a program's, from `start`, after their entries changed:
/// those of the root that it has loaded.
public func invalidateUserHere(_ start: Address<UserVirtual>, pages: Int) {
    for page in 0..<pages { amd64_invlpg(start.rawValue &+ UInt64(page) * 4096) }
}

/// There is no such instruction: `remoteInvalidation` is `.interrupts`.
public func invalidateUserOthers(_ start: Address<UserVirtual>, pages: Int, _ cpus: CpuSet) {
    panic("amd64 cannot invalidate another CPU's TLB")
}

/// Whether the CPU walks from this root now. CR3's low bits are not part of the address.
public func hasUserRoot(_ root: Address<Physical>) -> Bool {
    cpu_read_cr3() & 0x000f_ffff_ffff_f000 == root.rawValue
}

/// This CPU goes on with a program's root, whose kernel half is a copy of the kernel's
/// (`kernelRootSlots`), and forgets the programs' translations that it had. Interrupts are
/// masked.
public func loadUserRoot(_ root: Address<Physical>) {
    amd64_write_cr3(root.rawValue)
}

/// Back to the kernel's root, which is `kernelRoot`: no program's translation is left.
public func loadKernelRoot(_ kernelRoot: Address<Physical>) {
    amd64_write_cr3(kernelRoot.rawValue)
}

/// Before the first executable mapping of a frame. x86 keeps instructions and data in step.
public func syncInstructionCache(_ frame: Address<Physical>) {}

/// x86 has no instruction for the other CPUs: `kernel-memory` interrupts each.
public var remoteInvalidation: RemoteInvalidation { .interrupts }
#endif
