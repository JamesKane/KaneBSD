// SPDX-License-Identifier: BSD-2-Clause
import Core
import Signals

// Which signal a trap or a refused fault gives, per ISA: stock's `trap.c` of each. Numbers
// in, so that all three are tested on the build machine.

private func fault(_ signal: Signal, _ code: UInt64, at address: UInt64, trap: UInt64) -> SignalInfo {
    var info = SignalInfo(signal, SignalInfo.Code(rawValue: Int32(code)))
    info.address = address
    // `si_trapno`.
    info.reason = trap
    return info
}

/// Stock's `vm_fault_trap`: the signal and code of a fault that was refused. A FreeBSD
/// program made for 12 or later gets `SIGSEGV` for a protection that was violated.
private func refused(_ refusal: FaultRefusal) -> (Signal, UInt64) {
    // The same on the three.
    typealias L = AMD64Layout
    return switch refusal {
    case .notMapped, .failed: (.segmentation, L.SEGV_MAPERR)
    case .forbidden: (.segmentation, L.SEGV_ACCERR)
    case .noPage: (.bus, L.BUS_OBJERR)
    case .noMemory: (.bus, L.BUS_OOMERR)
    }
}

public enum AMD64Faults {
    private typealias L = AMD64Layout

    /// FreeBSD's number for the CPU's vector: what `si_trapno` and `mc_trapno` have. 0 for
    /// what is no exception of a program's.
    public static func trapNumber(vector: UInt32) -> UInt64 {
        switch vector {
        case 0: L.T_DIVIDE
        case 1: L.T_TRCTRAP
        case 3: L.T_BPTFLT
        case 4: L.T_OFLOW
        case 5: L.T_BOUND
        case 6: L.T_PRIVINFLT
        case 7: L.T_DNA
        case 8: L.T_DOUBLEFLT
        case 9: L.T_FPOPFLT
        case 10: L.T_TSSFLT
        case 11: L.T_SEGNPFLT
        case 12: L.T_STKFLT
        case 13: L.T_PROTFLT
        case 14: L.T_PAGEFLT
        case 16: L.T_ARITHTRAP
        case 17: L.T_ALIGNFLT
        case 19: L.T_XMMFLT
        default: 0
        }
    }

    /// Stock's `fpetable`: the code for what an x87 or SSE exception has raised and not
    /// masked, 0x40 being an x87 stack fault.
    public static func floatingCode(_ raised: UInt64) -> UInt64 {
        let isStack = raised & 0x40 != 0
        if raised & 0x01 != 0 { return isStack ? L.FPE_FLTSUB : L.FPE_FLTINV }
        if raised & 0x04 != 0 { return L.FPE_FLTDIV }
        if raised & 0x02 != 0 { return L.FPE_FLTUND }
        if raised & 0x08 != 0 { return L.FPE_FLTOVF }
        if raised & 0x10 != 0 { return L.FPE_FLTUND }
        if raised & 0x20 != 0 { return L.FPE_FLTRES }
        return isStack ? L.FPE_FLTSUB : 0
    }

    /// The exception with `vector`, at `pc`. The last three are the x87 control and status
    /// words and MXCSR, which only an arithmetic exception needs.
    public static func signal(
        vector: UInt32, pc: UInt64, control: UInt16 = 0, status: UInt16 = 0, mxcsr: UInt32 = 0
    ) -> SignalInfo {
        let (signal, code): (Signal, UInt64) = switch vector {
        case 0: (.arithmetic, L.FPE_INTDIV)
        case 1: (.trap, L.TRAP_TRACE)
        case 3: (.trap, L.TRAP_BRKPT)
        case 4: (.arithmetic, L.FPE_INTOVF)
        case 5: (.arithmetic, L.FPE_FLTSUB)
        case 6: (.illegalInstruction, L.ILL_PRVOPC)
        case 9: (.illegalInstruction, L.ILL_COPROC)
        case 11, 12: (.bus, L.BUS_ADRERR)
        case 16: (.arithmetic, floatingCode(UInt64(status) & (UInt64(~control & 0x3f) | 0x40)))
        case 17: (.bus, L.BUS_ADRALN)
        case 19: (.arithmetic, floatingCode(UInt64(mxcsr & (~mxcsr >> 7)) & 0x3f))
        default: (.bus, L.BUS_OBJERR)
        }
        return fault(signal, code, at: pc, trap: trapNumber(vector: vector))
    }

    public static func signal(refused refusal: FaultRefusal, at address: UInt64) -> SignalInfo {
        let (signal, code) = refused(refusal)
        return fault(signal, code, at: address, trap: L.T_PAGEFLT)
    }
}

public enum ARM64Faults {
    private typealias L = ARM64Layout

    /// The exception whose ESR_EL1 is `syndrome`, other than a fault that was refused.
    /// `si_trapno` is the exception's class.
    public static func signal(syndrome: UInt64, far: UInt64, pc: UInt64, sp: UInt64) -> SignalInfo {
        let kind = syndrome >> 26 & 0x3f
        let (signal, code, address): (Signal, UInt64, UInt64) = switch kind {
        // No such instruction, and SVE.
        case 0x00: (.illegalInstruction, L.ILL_ILLTRP, far)
        case 0x19: (.illegalInstruction, L.ILL_ILLTRP, pc)
        // A branch target that is none.
        case 0x0d: (.illegalInstruction, L.ILL_ILLOPC, pc)
        // A system register that is not the program's.
        case 0x18: (.illegalInstruction, L.ILL_PRVOPC, pc)
        // A pointer's signature that is wrong.
        case 0x1c: (.illegalInstruction, L.ILL_ILLOPN, pc)
        // `svc` with another number than 0 is not one of these: its class is 0x15.
        case 0x22: (.bus, L.BUS_ADRALN, pc)
        case 0x26: (.bus, L.BUS_ADRALN, sp)
        // An abort for alignment.
        case 0x20, 0x21, 0x24, 0x25: (.bus, syndrome & 0x3f == 0x21 ? L.BUS_ADRALN : L.BUS_OBJERR, pc)
        case 0x2c: (.arithmetic, floatingCode(syndrome), pc)
        case 0x30, 0x31, 0x3c: (.trap, L.TRAP_BRKPT, pc)
        case 0x32, 0x33: (.trap, L.TRAP_TRACE, pc)
        case 0x34, 0x35: (.trap, L.TRAP_TRACE, far)
        default: (.bus, L.BUS_OBJERR, pc)
        }
        return fault(signal, code, at: address, trap: kind)
    }

    /// Stock's `fpe_trap`: the syndrome says which exception only when its bit 23 is set.
    private static func floatingCode(_ syndrome: UInt64) -> UInt64 {
        if syndrome & 1 << 23 == 0 { return L.FPE_FLTIDO }
        if syndrome & 0x01 != 0 { return L.FPE_FLTINV }
        if syndrome & 0x02 != 0 { return L.FPE_FLTDIV }
        if syndrome & 0x04 != 0 { return L.FPE_FLTOVF }
        if syndrome & 0x08 != 0 { return L.FPE_FLTUND }
        if syndrome & 0x10 != 0 { return L.FPE_FLTRES }
        return L.FPE_FLTIDO
    }

    public static func signal(refused refusal: FaultRefusal, syndrome: UInt64, far: UInt64) -> SignalInfo {
        let (signal, code) = refused(refusal)
        return fault(signal, code, at: far, trap: syndrome >> 26 & 0x3f)
    }
}

public enum RISCV64Faults {
    private typealias L = RISCV64Layout

    /// The exception with `cause`, at `pc`. `si_trapno` is the cause.
    public static func signal(cause: UInt64, pc: UInt64) -> SignalInfo {
        let (signal, code): (Signal, UInt64) = switch cause {
        // Misaligned: instruction, load and store.
        case 0, 4, 6: (.bus, L.BUS_ADRALN)
        // Access faults.
        case 1, 5, 7: (.bus, L.BUS_ADRERR)
        case 2: (.illegalInstruction, L.ILL_ILLTRP)
        case 3: (.trap, L.TRAP_BRKPT)
        default: (.bus, L.BUS_OBJERR)
        }
        return fault(signal, code, at: pc, trap: cause)
    }

    public static func signal(refused refusal: FaultRefusal, cause: UInt64, value: UInt64) -> SignalInfo {
        let (signal, code) = refused(refusal)
        return fault(signal, code, at: value, trap: cause)
    }
}
