// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Testing

// What a program may set in its registers, against numbers written out from the manuals and
// from stock's rules (docs/lld/syscall-path.md, Waiting, signals and restarts).

@Suite struct UserRulesTests {
    /// Interrupts on and the bit that is always set, then each flag on its own.
    @Test func amd64FlagsOfAProgramsOwn() {
        #expect(AMD64UserRules.initialFlags == 0x202)
        // CF, PF, AF, ZF, SF, TF, DF, OF, NT, RF, AC, ID.
        for bit in [0, 2, 4, 6, 7, 8, 10, 11, 14, 16, 18, 21] {
            #expect(AMD64UserRules.flags(0x202 | 1 << bit, over: 0x202) == 0x202 | 1 << bit, "bit \(bit)")
            #expect(AMD64UserRules.flags(0x202, over: 0x202 | 1 << bit) == 0x202, "bit \(bit) off")
        }
    }

    @Test func amd64FlagsOfTheKernels() {
        // The fixed bit, IF, IOPL, VM, VIF, VIP, and the reserved ones.
        for bit in [1, 3, 5, 9, 12, 13, 15, 17, 19, 20, 22, 31, 32, 63] {
            #expect(AMD64UserRules.flags(0x202 ^ 1 << bit, over: 0x202) == nil, "bit \(bit)")
        }
    }

    @Test func amd64Selectors() {
        #expect(AMD64UserRules.accepts(code: 0x43, stack: 0x3b))
        // The kernel's, a null one, 32-bit code, and each with another ring.
        for code: UInt64 in [0, 0x20, 0x33, 0x40, 0x42, 0x10043] {
            #expect(!AMD64UserRules.accepts(code: code, stack: 0x3b), "cs \(code)")
        }
        for stack: UInt64 in [0, 0x28, 0x38, 0x43] {
            #expect(!AMD64UserRules.accepts(code: 0x43, stack: stack), "ss \(stack)")
        }
    }

    @Test func amd64WhereAProgramCanBeSent() {
        #expect(AMD64UserRules.isReachable(0))
        #expect(AMD64UserRules.isReachable(0x7fff_ffff_ffff))
        #expect(!AMD64UserRules.isReachable(0x8000_0000_0000))
        #expect(!AMD64UserRules.isReachable(0xffff_8000_0000_0000))
        #expect(!AMD64UserRules.isReachable(0x8000_0000_0000_0000))
    }

    @Test func arm64State() {
        #expect(ARM64UserRules.initialState == 0)
        // N, Z, C, V, SS and the rest above the mode.
        for state: UInt64 in [0x8000_0000, 0x4000_0000, 0x2000_0000, 0x1000_0000, 0x0020_0000, 0x0040_0000] {
            #expect(ARM64UserRules.state(state, over: 0) == state)
        }
        // EL1t, EL1h, EL2h, AArch32, and each of D, A, I, F.
        for state: UInt64 in [0x4, 0x5, 0x9, 0x10, 0x200, 0x100, 0x80, 0x40] {
            #expect(ARM64UserRules.state(state, over: 0) == nil, "spsr \(state)")
        }
    }

    @Test func riscv64Status() {
        // From a kernel's status with SIE, SPP, SUM, MXR, FS and VS set: SPIE and FS as
        // *initial*, UXL kept, and none of those.
        let kernel: UInt64 = 0x2_0000_0000 | 0x80000 | 0x40000 | 0x6000 | 0x600 | 0x100 | 0x2
        #expect(RISCV64UserRules.initialStatus(from: kernel) == 0x2_0000_2020)
        let old: UInt64 = 0x2_0000_2020
        // SD, XS, FS, UPIE, UIE may differ.
        for bit in [63, 15, 16, 13, 14, 4, 0] {
            #expect(RISCV64UserRules.status(old ^ 1 << bit, over: old) == old ^ 1 << bit, "bit \(bit)")
        }
        // SIE, SPIE, SPP, VS, SUM, MXR and UXL may not.
        for bit in [1, 5, 8, 9, 10, 18, 19, 32, 33] {
            #expect(RISCV64UserRules.status(old ^ 1 << bit, over: old) == nil, "bit \(bit)")
        }
    }
}
