// SPDX-License-Identifier: BSD-2-Clause
// Written by `./kb abi` from FreeBSD's sources. Do not edit.
//
// FreeBSD's offsets and numbers for a signal's frame, of each ISA.

public enum AMD64Layout {
    public enum __mcontext {
        public static var size: UInt64 { 800 }
        public static var mc_onstack: UInt64 { 0 }
        public static var mc_rdi: UInt64 { 8 }
        public static var mc_rsi: UInt64 { 16 }
        public static var mc_rdx: UInt64 { 24 }
        public static var mc_rcx: UInt64 { 32 }
        public static var mc_r8: UInt64 { 40 }
        public static var mc_r9: UInt64 { 48 }
        public static var mc_rax: UInt64 { 56 }
        public static var mc_rbx: UInt64 { 64 }
        public static var mc_rbp: UInt64 { 72 }
        public static var mc_r10: UInt64 { 80 }
        public static var mc_r11: UInt64 { 88 }
        public static var mc_r12: UInt64 { 96 }
        public static var mc_r13: UInt64 { 104 }
        public static var mc_r14: UInt64 { 112 }
        public static var mc_r15: UInt64 { 120 }
        public static var mc_trapno: UInt64 { 128 }
        public static var mc_fs: UInt64 { 132 }
        public static var mc_gs: UInt64 { 134 }
        public static var mc_addr: UInt64 { 136 }
        public static var mc_flags: UInt64 { 144 }
        public static var mc_es: UInt64 { 148 }
        public static var mc_ds: UInt64 { 150 }
        public static var mc_err: UInt64 { 152 }
        public static var mc_rip: UInt64 { 160 }
        public static var mc_cs: UInt64 { 168 }
        public static var mc_rflags: UInt64 { 176 }
        public static var mc_rsp: UInt64 { 184 }
        public static var mc_ss: UInt64 { 192 }
        public static var mc_len: UInt64 { 200 }
        public static var mc_fpformat: UInt64 { 208 }
        public static var mc_ownedfp: UInt64 { 216 }
        public static var mc_fpstate: UInt64 { 224 }
        public static var mc_fsbase: UInt64 { 736 }
        public static var mc_gsbase: UInt64 { 744 }
        public static var mc_xfpustate: UInt64 { 752 }
        public static var mc_xfpustate_len: UInt64 { 760 }
        public static var mc_tlsbase: UInt64 { 768 }
        public static var mc_spare: UInt64 { 776 }
    }
    public enum __siginfo {
        public static var size: UInt64 { 80 }
        public static var si_signo: UInt64 { 0 }
        public static var si_errno: UInt64 { 4 }
        public static var si_code: UInt64 { 8 }
        public static var si_pid: UInt64 { 12 }
        public static var si_uid: UInt64 { 16 }
        public static var si_status: UInt64 { 20 }
        public static var si_addr: UInt64 { 24 }
        public static var si_value: UInt64 { 32 }
        public static var _reason: UInt64 { 40 }
    }
    public enum __ucontext {
        public static var size: UInt64 { 880 }
        public static var uc_sigmask: UInt64 { 0 }
        public static var uc_mcontext: UInt64 { 16 }
        public static var uc_link: UInt64 { 816 }
        public static var uc_stack: UInt64 { 824 }
        public static var uc_flags: UInt64 { 848 }
        public static var __spare__: UInt64 { 852 }
    }
    public enum sigaltstack {
        public static var size: UInt64 { 24 }
        public static var ss_sp: UInt64 { 0 }
        public static var ss_size: UInt64 { 8 }
        public static var ss_flags: UInt64 { 16 }
    }
    public enum sigframe {
        public static var size: UInt64 { 976 }
        public static var sf_ahu: UInt64 { 0 }
        public static var sf_uc: UInt64 { 16 }
        public static var sf_si: UInt64 { 896 }
    }
    public static var BUS_ADRALN: UInt64 { 0x1 }
    public static var BUS_ADRERR: UInt64 { 0x2 }
    public static var BUS_OBJERR: UInt64 { 0x3 }
    public static var BUS_OOMERR: UInt64 { 0x64 }
    public static var FPE_FLTDIV: UInt64 { 0x3 }
    public static var FPE_FLTIDO: UInt64 { 0x9 }
    public static var FPE_FLTINV: UInt64 { 0x7 }
    public static var FPE_FLTOVF: UInt64 { 0x4 }
    public static var FPE_FLTRES: UInt64 { 0x6 }
    public static var FPE_FLTSUB: UInt64 { 0x8 }
    public static var FPE_FLTUND: UInt64 { 0x5 }
    public static var FPE_INTDIV: UInt64 { 0x2 }
    public static var FPE_INTOVF: UInt64 { 0x1 }
    public static var ILL_BADSTK: UInt64 { 0x8 }
    public static var ILL_COPROC: UInt64 { 0x7 }
    public static var ILL_ILLADR: UInt64 { 0x3 }
    public static var ILL_ILLOPC: UInt64 { 0x1 }
    public static var ILL_ILLOPN: UInt64 { 0x2 }
    public static var ILL_ILLTRP: UInt64 { 0x4 }
    public static var ILL_PRVOPC: UInt64 { 0x5 }
    public static var ILL_PRVREG: UInt64 { 0x6 }
    public static var SEGV_ACCERR: UInt64 { 0x2 }
    public static var SEGV_MAPERR: UInt64 { 0x1 }
    public static var SEGV_MTEAERR: UInt64 { 0xc8 }
    public static var SEGV_MTESERR: UInt64 { 0xc9 }
    public static var SEGV_PKUERR: UInt64 { 0x64 }
    public static var TRAP_BRKPT: UInt64 { 0x1 }
    public static var TRAP_CAP: UInt64 { 0x4 }
    public static var TRAP_DTRACE: UInt64 { 0x3 }
    public static var TRAP_TRACE: UInt64 { 0x2 }
    public static var T_ALIGNFLT: UInt64 { 0xe }
    public static var T_ARITHTRAP: UInt64 { 0x6 }
    public static var T_BOUND: UInt64 { 0x15 }
    public static var T_BPTFLT: UInt64 { 0x3 }
    public static var T_DIVIDE: UInt64 { 0x12 }
    public static var T_DNA: UInt64 { 0x16 }
    public static var T_DOUBLEFLT: UInt64 { 0x17 }
    public static var T_DTRACE_RET: UInt64 { 0x20 }
    public static var T_FPOPFLT: UInt64 { 0x18 }
    public static var T_MCHK: UInt64 { 0x1c }
    public static var T_NMI: UInt64 { 0x13 }
    public static var T_OFLOW: UInt64 { 0x14 }
    public static var T_PAGEFLT: UInt64 { 0xc }
    public static var T_PRIVINFLT: UInt64 { 0x1 }
    public static var T_PROTFLT: UInt64 { 0x9 }
    public static var T_RESERVED: UInt64 { 0x1e }
    public static var T_SEGNPFLT: UInt64 { 0x1a }
    public static var T_STKFLT: UInt64 { 0x1b }
    public static var T_TRCTRAP: UInt64 { 0xa }
    public static var T_TSSFLT: UInt64 { 0x19 }
    public static var T_XMMFLT: UInt64 { 0x1d }
    public static var _MC_FLAG_MASK: UInt64 { 0xf }
    public static var _MC_FPFMT_NODEV: UInt64 { 0x10000 }
    public static var _MC_FPFMT_XMM: UInt64 { 0x10002 }
    public static var _MC_FPOWNED_FPU: UInt64 { 0x20001 }
    public static var _MC_FPOWNED_NONE: UInt64 { 0x20000 }
    public static var _MC_FPOWNED_PCB: UInt64 { 0x20002 }
    public static var _MC_HASBASES: UInt64 { 0x2 }
    public static var _MC_HASFPXSTATE: UInt64 { 0x4 }
    public static var _MC_HASSEGS: UInt64 { 0x1 }
    public static var _MC_HASTLSBASE: UInt64 { 0x8 }
    public static var __MINSIGSTKSZ: UInt64 { 0x800 }
}

public enum ARM64Layout {
    public enum __mcontext {
        public static var size: UInt64 { 880 }
        public static var mc_gpregs: UInt64 { 0 }
        public static var mc_fpregs: UInt64 { 272 }
        public static var mc_flags: UInt64 { 800 }
        public static var mc_pad: UInt64 { 804 }
        public static var mc_ptr: UInt64 { 808 }
        public static var mc_esr: UInt64 { 816 }
        public static var mc_spare: UInt64 { 824 }
    }
    public enum __siginfo {
        public static var size: UInt64 { 80 }
        public static var si_signo: UInt64 { 0 }
        public static var si_errno: UInt64 { 4 }
        public static var si_code: UInt64 { 8 }
        public static var si_pid: UInt64 { 12 }
        public static var si_uid: UInt64 { 16 }
        public static var si_status: UInt64 { 20 }
        public static var si_addr: UInt64 { 24 }
        public static var si_value: UInt64 { 32 }
        public static var _reason: UInt64 { 40 }
    }
    public enum __ucontext {
        public static var size: UInt64 { 960 }
        public static var uc_sigmask: UInt64 { 0 }
        public static var uc_mcontext: UInt64 { 16 }
        public static var uc_link: UInt64 { 896 }
        public static var uc_stack: UInt64 { 904 }
        public static var uc_flags: UInt64 { 928 }
        public static var __spare__: UInt64 { 932 }
    }
    public enum arm64_reg_context {
        public static var size: UInt64 { 8 }
        public static var ctx_id: UInt64 { 0 }
        public static var ctx_size: UInt64 { 4 }
    }
    public enum fpregs {
        public static var size: UInt64 { 528 }
        public static var fp_q: UInt64 { 0 }
        public static var fp_sr: UInt64 { 512 }
        public static var fp_cr: UInt64 { 516 }
        public static var fp_flags: UInt64 { 520 }
        public static var fp_pad: UInt64 { 524 }
    }
    public enum gpregs {
        public static var size: UInt64 { 272 }
        public static var gp_x: UInt64 { 0 }
        public static var gp_lr: UInt64 { 240 }
        public static var gp_sp: UInt64 { 248 }
        public static var gp_elr: UInt64 { 256 }
        public static var gp_spsr: UInt64 { 264 }
    }
    public enum sigaltstack {
        public static var size: UInt64 { 24 }
        public static var ss_sp: UInt64 { 0 }
        public static var ss_size: UInt64 { 8 }
        public static var ss_flags: UInt64 { 16 }
    }
    public enum sigframe {
        public static var size: UInt64 { 1040 }
        public static var sf_si: UInt64 { 0 }
        public static var sf_uc: UInt64 { 80 }
    }
    public static var ARM64_CTX_END: UInt64 { 0xa5a5a5a5 }
    public static var ARM64_CTX_SVE: UInt64 { 0x657673 }
    public static var BUS_ADRALN: UInt64 { 0x1 }
    public static var BUS_ADRERR: UInt64 { 0x2 }
    public static var BUS_OBJERR: UInt64 { 0x3 }
    public static var BUS_OOMERR: UInt64 { 0x64 }
    public static var FPE_FLTDIV: UInt64 { 0x3 }
    public static var FPE_FLTIDO: UInt64 { 0x9 }
    public static var FPE_FLTINV: UInt64 { 0x7 }
    public static var FPE_FLTOVF: UInt64 { 0x4 }
    public static var FPE_FLTRES: UInt64 { 0x6 }
    public static var FPE_FLTSUB: UInt64 { 0x8 }
    public static var FPE_FLTUND: UInt64 { 0x5 }
    public static var FPE_INTDIV: UInt64 { 0x2 }
    public static var FPE_INTOVF: UInt64 { 0x1 }
    public static var ILL_BADSTK: UInt64 { 0x8 }
    public static var ILL_COPROC: UInt64 { 0x7 }
    public static var ILL_ILLADR: UInt64 { 0x3 }
    public static var ILL_ILLOPC: UInt64 { 0x1 }
    public static var ILL_ILLOPN: UInt64 { 0x2 }
    public static var ILL_ILLTRP: UInt64 { 0x4 }
    public static var ILL_PRVOPC: UInt64 { 0x5 }
    public static var ILL_PRVREG: UInt64 { 0x6 }
    public static var SEGV_ACCERR: UInt64 { 0x2 }
    public static var SEGV_MAPERR: UInt64 { 0x1 }
    public static var SEGV_MTEAERR: UInt64 { 0xc8 }
    public static var SEGV_MTESERR: UInt64 { 0xc9 }
    public static var SEGV_PKUERR: UInt64 { 0x64 }
    public static var TRAP_BRKPT: UInt64 { 0x1 }
    public static var TRAP_CAP: UInt64 { 0x4 }
    public static var TRAP_DTRACE: UInt64 { 0x3 }
    public static var TRAP_TRACE: UInt64 { 0x2 }
    public static var T_ALIGNFLT: UInt64 { 0xe }
    public static var T_ARITHTRAP: UInt64 { 0x6 }
    public static var T_BOUND: UInt64 { 0x15 }
    public static var T_BPTFLT: UInt64 { 0x3 }
    public static var T_DIVIDE: UInt64 { 0x12 }
    public static var T_DNA: UInt64 { 0x16 }
    public static var T_DOUBLEFLT: UInt64 { 0x17 }
    public static var T_DTRACE_RET: UInt64 { 0x20 }
    public static var T_FPOPFLT: UInt64 { 0x18 }
    public static var T_MCHK: UInt64 { 0x1c }
    public static var T_NMI: UInt64 { 0x13 }
    public static var T_OFLOW: UInt64 { 0x14 }
    public static var T_PAGEFLT: UInt64 { 0xc }
    public static var T_PRIVINFLT: UInt64 { 0x1 }
    public static var T_PROTFLT: UInt64 { 0x9 }
    public static var T_RESERVED: UInt64 { 0x1e }
    public static var T_SEGNPFLT: UInt64 { 0x1a }
    public static var T_STKFLT: UInt64 { 0x1b }
    public static var T_TRCTRAP: UInt64 { 0xa }
    public static var T_TSSFLT: UInt64 { 0x19 }
    public static var T_XMMFLT: UInt64 { 0x1d }
    public static var _MC_ESR_VALID: UInt64 { 0x2 }
    public static var _MC_FP_VALID: UInt64 { 0x1 }
    public static var __MINSIGSTKSZ: UInt64 { 0x1000 }
}

public enum RISCV64Layout {
    public enum __mcontext {
        public static var size: UInt64 { 864 }
        public static var mc_gpregs: UInt64 { 0 }
        public static var mc_fpregs: UInt64 { 264 }
        public static var mc_flags: UInt64 { 792 }
        public static var mc_pad: UInt64 { 796 }
        public static var mc_ptr: UInt64 { 800 }
        public static var mc_spare: UInt64 { 808 }
    }
    public enum __siginfo {
        public static var size: UInt64 { 80 }
        public static var si_signo: UInt64 { 0 }
        public static var si_errno: UInt64 { 4 }
        public static var si_code: UInt64 { 8 }
        public static var si_pid: UInt64 { 12 }
        public static var si_uid: UInt64 { 16 }
        public static var si_status: UInt64 { 20 }
        public static var si_addr: UInt64 { 24 }
        public static var si_value: UInt64 { 32 }
        public static var _reason: UInt64 { 40 }
    }
    public enum __ucontext {
        public static var size: UInt64 { 936 }
        public static var uc_sigmask: UInt64 { 0 }
        public static var uc_mcontext: UInt64 { 16 }
        public static var uc_link: UInt64 { 880 }
        public static var uc_stack: UInt64 { 888 }
        public static var uc_flags: UInt64 { 912 }
        public static var __spare__: UInt64 { 916 }
    }
    public enum fpregs {
        public static var size: UInt64 { 528 }
        public static var fp_x: UInt64 { 0 }
        public static var fp_fcsr: UInt64 { 512 }
        public static var fp_flags: UInt64 { 520 }
        public static var pad: UInt64 { 524 }
    }
    public enum gpregs {
        public static var size: UInt64 { 264 }
        public static var gp_ra: UInt64 { 0 }
        public static var gp_sp: UInt64 { 8 }
        public static var gp_gp: UInt64 { 16 }
        public static var gp_tp: UInt64 { 24 }
        public static var gp_t: UInt64 { 32 }
        public static var gp_s: UInt64 { 88 }
        public static var gp_a: UInt64 { 184 }
        public static var gp_sepc: UInt64 { 248 }
        public static var gp_sstatus: UInt64 { 256 }
    }
    public enum riscv_reg_context {
        public static var size: UInt64 { 8 }
        public static var ctx_id: UInt64 { 0 }
        public static var ctx_size: UInt64 { 4 }
    }
    public enum sigaltstack {
        public static var size: UInt64 { 24 }
        public static var ss_sp: UInt64 { 0 }
        public static var ss_size: UInt64 { 8 }
        public static var ss_flags: UInt64 { 16 }
    }
    public enum sigframe {
        public static var size: UInt64 { 1016 }
        public static var sf_si: UInt64 { 0 }
        public static var sf_uc: UInt64 { 80 }
    }
    public static var BUS_ADRALN: UInt64 { 0x1 }
    public static var BUS_ADRERR: UInt64 { 0x2 }
    public static var BUS_OBJERR: UInt64 { 0x3 }
    public static var BUS_OOMERR: UInt64 { 0x64 }
    public static var FPE_FLTDIV: UInt64 { 0x3 }
    public static var FPE_FLTIDO: UInt64 { 0x9 }
    public static var FPE_FLTINV: UInt64 { 0x7 }
    public static var FPE_FLTOVF: UInt64 { 0x4 }
    public static var FPE_FLTRES: UInt64 { 0x6 }
    public static var FPE_FLTSUB: UInt64 { 0x8 }
    public static var FPE_FLTUND: UInt64 { 0x5 }
    public static var FPE_INTDIV: UInt64 { 0x2 }
    public static var FPE_INTOVF: UInt64 { 0x1 }
    public static var ILL_BADSTK: UInt64 { 0x8 }
    public static var ILL_COPROC: UInt64 { 0x7 }
    public static var ILL_ILLADR: UInt64 { 0x3 }
    public static var ILL_ILLOPC: UInt64 { 0x1 }
    public static var ILL_ILLOPN: UInt64 { 0x2 }
    public static var ILL_ILLTRP: UInt64 { 0x4 }
    public static var ILL_PRVOPC: UInt64 { 0x5 }
    public static var ILL_PRVREG: UInt64 { 0x6 }
    public static var RISCV_CTX_MAGIC_END: UInt64 { 0x0 }
    public static var RISCV_CTX_MAGIC_VS: UInt64 { 0x53465457 }
    public static var SEGV_ACCERR: UInt64 { 0x2 }
    public static var SEGV_MAPERR: UInt64 { 0x1 }
    public static var SEGV_MTEAERR: UInt64 { 0xc8 }
    public static var SEGV_MTESERR: UInt64 { 0xc9 }
    public static var SEGV_PKUERR: UInt64 { 0x64 }
    public static var TRAP_BRKPT: UInt64 { 0x1 }
    public static var TRAP_CAP: UInt64 { 0x4 }
    public static var TRAP_DTRACE: UInt64 { 0x3 }
    public static var TRAP_TRACE: UInt64 { 0x2 }
    public static var T_ALIGNFLT: UInt64 { 0xe }
    public static var T_ARITHTRAP: UInt64 { 0x6 }
    public static var T_BOUND: UInt64 { 0x15 }
    public static var T_BPTFLT: UInt64 { 0x3 }
    public static var T_DIVIDE: UInt64 { 0x12 }
    public static var T_DNA: UInt64 { 0x16 }
    public static var T_DOUBLEFLT: UInt64 { 0x17 }
    public static var T_DTRACE_RET: UInt64 { 0x20 }
    public static var T_FPOPFLT: UInt64 { 0x18 }
    public static var T_MCHK: UInt64 { 0x1c }
    public static var T_NMI: UInt64 { 0x13 }
    public static var T_OFLOW: UInt64 { 0x14 }
    public static var T_PAGEFLT: UInt64 { 0xc }
    public static var T_PRIVINFLT: UInt64 { 0x1 }
    public static var T_PROTFLT: UInt64 { 0x9 }
    public static var T_RESERVED: UInt64 { 0x1e }
    public static var T_SEGNPFLT: UInt64 { 0x1a }
    public static var T_STKFLT: UInt64 { 0x1b }
    public static var T_TRCTRAP: UInt64 { 0xa }
    public static var T_TSSFLT: UInt64 { 0x19 }
    public static var T_XMMFLT: UInt64 { 0x1d }
    public static var _MC_FP_VALID: UInt64 { 0x1 }
    public static var __MINSIGSTKSZ: UInt64 { 0x1000 }
}
