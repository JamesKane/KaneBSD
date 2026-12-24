// SPDX-License-Identifier: BSD-2-Clause
import ArchC

/// What the loader leaves behind when it jumps to the kernel.
public struct Handoff {
    /// The loader's metadata list. A kernel-virtual address on every ISA, whatever the
    /// CPU is translating with at the time.
    public let metadata: UInt64
    /// Where free memory starts. Only the amd64 loader passes it. Elsewhere it is 0, and
    /// the metadata has it.
    public let kernelEnd: UInt64
    /// The entry point's address, as the CPU found it and as it was linked. They differ
    /// where the loader starts the kernel without mapping it.
    public let runningAt: UInt64
    public let linkedAt: UInt64

    public init(metadata: UInt64, kernelEnd: UInt64, runningAt: UInt64, linkedAt: UInt64) {
        self.metadata = metadata
        self.kernelEnd = kernelEnd
        self.runningAt = runningAt
        self.linkedAt = linkedAt
    }

    public func report(to console: inout EarlyConsole) {
        func line(_ name: StaticString, _ value: UInt64) {
            console.write("  ")
            console.write(name)
            console.write(" ")
            console.write(hex: value)
            console.write("\n")
        }
        line("running at", runningAt)
        line("linked at ", linkedAt)
        line("metadata  ", metadata)
        line("kernel end", kernelEnd)
        #if arch(x86_64)
        line("cr0       ", cpu_read_cr0())
        line("cr3       ", cpu_read_cr3())
        line("cr4       ", cpu_read_cr4())
        line("efer      ", cpu_read_efer())
        #elseif arch(arm64)
        let level = cpu_read_currentel() >> 2
        line("level     ", level)
        line("sctlr     ", level == 2 ? cpu_read_sctlr_el2() : cpu_read_sctlr_el1())
        line("ttbr0     ", level == 2 ? cpu_read_ttbr0_el2() : cpu_read_ttbr0_el1())
        line("tcr       ", level == 2 ? cpu_read_tcr_el2() : cpu_read_tcr_el1())
        #elseif arch(riscv64)
        line("satp      ", cpu_read_satp())
        line("sstatus   ", cpu_read_sstatus())
        #endif
    }
}
