// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Where things are in the kernel's half of the address space (docs/lld/kernel-layout.md,
/// The address map). All three are compiled everywhere, so that the host can test them.
public struct AddressMap: Sendable {
    public struct Region: Sendable {
        public let start: UInt64
        public let size: UInt64
        /// The last address in it. The end itself may not fit in 64 bits.
        public var last: UInt64 { start + (size - 1) }

        public func contains(_ address: Address<KernelVirtual>) -> Bool {
            address.rawValue >= start && address.rawValue <= last
        }
    }

    /// All RAM.
    public let direct: Region
    /// One record for each frame of the direct map.
    public let frameRecords: Region
    /// Stacks, CPUs' areas, device registers and large allocations.
    public let dynamic: Region
    public let image: Region
    /// How much one entry of the root table spans.
    public let rootEntrySpan: UInt64

    @inline(__always) public static var amd64: AddressMap {
        AddressMap(direct: Region(start: 0xffff_8000_0000_0000, size: 64 << 40),
                   frameRecords: Region(start: 0xffff_e000_0000_0000, size: 1 << 40),
                   dynamic: Region(start: 0xffff_f000_0000_0000, size: 1 << 40),
                   image: Region(start: 0xffff_ffff_8000_0000, size: 2 << 30), rootEntrySpan: 1 << 39)
    }
    @inline(__always) public static var arm64: AddressMap {
        AddressMap(direct: Region(start: 0xffff_8000_0000_0000, size: 64 << 40),
                   frameRecords: Region(start: 0xffff_e000_0000_0000, size: 1 << 40),
                   dynamic: Region(start: 0xffff_f000_0000_0000, size: 1 << 40),
                   image: Region(start: 0xffff_0000_0000_0000, size: 1 << 30), rootEntrySpan: 1 << 39)
    }
    /// Sv39.
    @inline(__always) public static var riscv64: AddressMap {
        AddressMap(direct: Region(start: 0xffff_ffd0_0000_0000, size: 128 << 30),
                   frameRecords: Region(start: 0xffff_ffc8_0000_0000, size: 4 << 30),
                   dynamic: Region(start: 0xffff_ffc1_0000_0000, size: 16 << 30),
                   image: Region(start: 0xffff_ffc0_0000_0000, size: 1 << 30), rootEntrySpan: 1 << 30)
    }

    #if arch(x86_64)
    @inline(__always) public static var kernel: AddressMap { amd64 }
    #elseif arch(arm64)
    @inline(__always) public static var kernel: AddressMap { arm64 }
    #elseif arch(riscv64)
    @inline(__always) public static var kernel: AddressMap { riscv64 }
    #endif

    /// The dynamic region's first slot is kept for the early console's registers.
    public var earlyConsole: Address<KernelVirtual> { Address(dynamic.start) }
}

/// A slot of the dynamic region, and a stack's two halves in it: the lower one is never
/// mapped, so bit 14 is set in every address of a stack and clear in its guard.
public enum StackSlot {
    public static var size: UInt64 { 32 << 10 }
    public static var stackSize: UInt64 { 16 << 10 }
}
