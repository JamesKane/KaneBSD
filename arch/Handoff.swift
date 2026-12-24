// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import KernelFoundation

/// What the loader leaves behind when it jumps to the kernel.
public struct Handoff {
    /// The loader's metadata list, at an address that can be read until the kernel changes
    /// to its own page tables.
    public let metadata: UInt64
    /// Where free memory starts, as a linked address. Only the amd64 loader passes it.
    /// Elsewhere it is 0, and the metadata has it.
    public let kernelEnd: UInt64
    /// Where the first byte of the image is in memory.
    public let imagePhysical: Address<Physical>

    public init(metadata: UInt64, kernelEnd: UInt64, imagePhysical: UInt64) {
        self.metadata = metadata
        self.kernelEnd = kernelEnd
        self.imagePhysical = Address(imagePhysical)
    }

    public func report() {
        log("  image at \(imagePhysical), metadata at \(hex: metadata), kernel end \(hex: kernelEnd)")
        #if arch(x86_64)
        log("  cr0 \(hex: cpu_read_cr0()) cr3 \(hex: cpu_read_cr3()) cr4 \(hex: cpu_read_cr4()) efer \(hex: cpu_read_efer())")
        #elseif arch(arm64)
        let level = cpu_read_currentel() >> 2
        let sctlr = level == 2 ? cpu_read_sctlr_el2() : cpu_read_sctlr_el1()
        let ttbr0 = level == 2 ? cpu_read_ttbr0_el2() : cpu_read_ttbr0_el1()
        let tcr = level == 2 ? cpu_read_tcr_el2() : cpu_read_tcr_el1()
        log("  exception level \(level), sctlr \(hex: sctlr) ttbr0 \(hex: ttbr0) tcr \(hex: tcr)")
        #elseif arch(riscv64)
        log("  satp \(hex: cpu_read_satp()) sstatus \(hex: cpu_read_sstatus())")
        #endif
    }
}
