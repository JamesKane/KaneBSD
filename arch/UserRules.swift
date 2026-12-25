// SPDX-License-Identifier: BSD-2-Clause

// What a program may set in its registers, and what it starts with (docs/lld/syscall-path.md,
// Waiting, signals and restarts: stock's rules for `rflags`, segments, `spsr` and `sstatus`).
// Plain words, so that the three are tested on the build machine. `UserFrame` applies them.

public enum AMD64UserRules {
    /// Stock's `PSL_USERCHANGE`: CF, PF, AF, ZF, SF, TF, DF, OF, NT, RF, AC and ID. The
    /// others, IF and IOPL among them, stay as the kernel has them.
    public static var changeableFlags: UInt64 { 0x25_4dd5 }
    /// IF, and the bit that is always set.
    public static var initialFlags: UInt64 { 0x202 }
    public static var codeSelector: UInt64 { 0x43 }
    public static var stackSelector: UInt64 { 0x3b }

    /// Nil where stock refuses (`EFL_SECURE`): `new` differs from `old` in a bit that is
    /// not the program's.
    public static func flags(_ new: UInt64, over old: UInt64) -> UInt64? {
        (new ^ old) & ~changeableFlags == 0 ? new : nil
    }

    /// There are no 32-bit programs (charter D3), so there is one selector of each. A frame
    /// with any other would fault as `iretq` loads it, in the kernel.
    public static func accepts(code: UInt64, stack: UInt64) -> Bool { code == codeSelector && stack == stackSelector }

    /// Whether a program can be sent there. `sysretq` and, on some CPUs, `iretq` fault in
    /// the kernel for any other. Any address in the user half is one, mapped or not.
    public static func isReachable(_ address: UInt64) -> Bool { address < 1 << 47 }
}

public enum ARM64UserRules {
    /// M is EL0t, AArch64, and D, A, I and F are clear.
    public static var initialState: UInt64 { 0 }

    /// Stock's rule (`set_mcontext`): the mode is EL0t of AArch64, and D, A, I and F are as
    /// they were. Nil otherwise.
    public static func state(_ new: UInt64, over old: UInt64) -> UInt64? {
        new & 0x1f == 0 && new & 0x3c0 == old & 0x3c0 ? new : nil
    }
}

public enum RISCV64UserRules {
    private static var interrupts: UInt64 { 1 << 1 }        // SIE
    private static var userInterrupts: UInt64 { 1 << 0 }    // UIE
    private static var interruptsBefore: UInt64 { 1 << 5 }  // SPIE
    private static var userBefore: UInt64 { 1 << 4 }        // UPIE
    private static var supervisorBefore: UInt64 { 1 << 8 }  // SPP
    private static var vectorState: UInt64 { 3 << 9 }       // VS
    private static var floatState: UInt64 { 3 << 13 }       // FS
    private static var otherState: UInt64 { 3 << 15 }       // XS
    private static var userAccess: UInt64 { 1 << 18 }       // SUM
    private static var executableIsReadable: UInt64 { 1 << 19 }     // MXR
    private static var stateIsDirty: UInt64 { 1 << 63 }     // SD

    /// What a program starts with, from the kernel's own status: back to U-mode with
    /// interrupts on, floating point allowed and clean of anything, vectors off, and no way
    /// to another's pages.
    public static func initialStatus(from kernel: UInt64) -> UInt64 {
        kernel & ~(interrupts | supervisorBefore | vectorState | floatState | userAccess | executableIsReadable)
            | interruptsBefore | 1 << 13
    }

    /// Stock's rule (`set_mcontext`): nothing but SD, XS, FS, UPIE and UIE may differ. So
    /// SPP, which says where the return goes, and SUM stay. Nil otherwise.
    public static func status(_ new: UInt64, over old: UInt64) -> UInt64? {
        (new ^ old) & ~(stateIsDirty | otherState | floatState | userBefore | userInterrupts) == 0 ? new : nil
    }
}
