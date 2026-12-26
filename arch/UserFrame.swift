// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import KernelFoundation

/// The registers of a program while its thread is in the kernel. They are in the thread's
/// trap frame, and this is the only way to them for whoever is above this layer: what a
/// program may set is checked here (docs/lld/syscall-path.md, Waiting, signals and restarts).
///
/// It is the trap frame and nothing else, so that one can be lent as the other.
///
/// On amd64 a frame that `syscall` made goes back with `sysretq`, which loses %rcx and %r11
/// and gives zeros in %r8 to %r10, unless something but a result was changed here. Each such
/// change marks the frame as *full*.
@frozen public struct UserFrame: ~Copyable {
    var registers: trap_frame

    /// A copy of all, for a signal frame, `ptrace` and `fork`.
    public var all: TrapFrame { registers }

    public borrowing func copy() -> UserFrame { UserFrame(registers: registers) }

    public var programCounter: UInt64 { registers.programCounter }

    public var stackPointer: UInt64 {
        #if arch(x86_64)
        registers.rsp
        #else
        registers.sp
        #endif
    }

    /// The register in which a program says which system call it asks for.
    public var callNumber: UInt64 {
        #if arch(x86_64)
        registers.rax
        #elseif arch(arm64)
        registers.x.8
        #elseif arch(riscv64)
        registers.t.0
        #endif
    }

    /// How many arguments a system call has in registers.
    public static var registerArguments: Int {
        #if arch(x86_64)
        6
        #else
        8
        #endif
    }

    /// Argument `number` of a system call, from 0, below `registerArguments`. amd64 has the
    /// fourth where %rcx is, as stock.
    public func argument(_ number: Int) -> UInt64 {
        #if arch(x86_64)
        switch number {
        case 0: return registers.rdi
        case 1: return registers.rsi
        case 2: return registers.rdx
        case 3: return registers.rcx
        case 4: return registers.r8
        case 5: return registers.r9
        default: panic("argument \(number) of a system call is in no register")
        }
        #else
        #if arch(arm64)
        let a = (registers.x.0, registers.x.1, registers.x.2, registers.x.3,
                 registers.x.4, registers.x.5, registers.x.6, registers.x.7)
        #else
        let a = registers.a
        #endif
        switch number {
        case 0: return a.0
        case 1: return a.1
        case 2: return a.2
        case 3: return a.3
        case 4: return a.4
        case 5: return a.5
        case 6: return a.6
        case 7: return a.7
        default: panic("argument \(number) of a system call is in no register")
        }
        #endif
    }

    /// False for an address that the way back cannot be given: the program faults there
    /// itself. amd64 alone has such a one: `iretq` and `sysretq` would fault in the kernel.
    public var isReturnable: Bool {
        #if arch(x86_64)
        AMD64UserRules.isReachable(registers.rip)
        #else
        true
        #endif
    }

    // MARK: A system call's result

    /// Success. Without a second value amd64 leaves %rdx as it was, and the others give 0, as
    /// stock.
    public mutating func setResult(_ first: UInt64, _ second: UInt64? = nil) {
        #if arch(x86_64)
        registers.rax = first
        if let second { registers.rdx = second }
        registers.rflags &= ~1
        #elseif arch(arm64)
        registers.x.0 = first
        registers.x.1 = second ?? 0
        registers.spsr &= ~(1 << 29)
        #elseif arch(riscv64)
        registers.a.0 = first
        registers.a.1 = second ?? 0
        registers.t.0 = 0
        #endif
    }

    /// Failure: the carry flag and the number, or riscv64's `t0`.
    public mutating func setError(_ number: UInt64) {
        #if arch(x86_64)
        registers.rax = number
        registers.rflags |= 1
        #elseif arch(arm64)
        registers.x.0 = number
        registers.spsr |= 1 << 29
        #elseif arch(riscv64)
        registers.a.0 = number
        registers.t.0 = 1
        #endif
    }

    // MARK: Changes

    private mutating func markFull() {
        #if arch(x86_64)
        registers.flags |= UInt32(AMD64_FRAME_FULL)
        #endif
    }

    /// The system call runs again when the program does. Only for a frame of one whose
    /// result has not been set.
    public mutating func restartSystemCall() {
        markFull()
        #if arch(x86_64)
        // `syscall`'s length, which the entry put where an error code would be.
        registers.rip &-= registers.err
        registers.r10 = registers.rcx
        #elseif arch(arm64)
        registers.elr &-= 4
        #elseif arch(riscv64)
        registers.sepc &-= 4
        #endif
    }

    /// Undoes `restartSystemCall`: the program goes on after the call, which has failed
    /// with `error`. Only for a frame that it was done to.
    public mutating func endRestartedCall(_ error: UInt64) {
        markFull()
        #if arch(x86_64)
        registers.rip &+= registers.err
        #elseif arch(arm64)
        registers.elr &+= 4
        #elseif arch(riscv64)
        registers.sepc &+= 4
        #endif
        setError(error)
    }

    /// Any address. One that cannot be reached is a fault of the program's, on the way back.
    public mutating func setProgramCounter(_ address: UInt64) {
        markFull()
        #if arch(x86_64)
        registers.rip = address
        #elseif arch(arm64)
        registers.elr = address
        #elseif arch(riscv64)
        registers.sepc = address
        #endif
    }

    public mutating func setStackPointer(_ address: UInt64) {
        markFull()
        #if arch(x86_64)
        registers.rsp = address
        #else
        registers.sp = address
        #endif
    }

    public mutating func setArgument(_ number: Int, _ value: UInt64) {
        markFull()
        #if arch(x86_64)
        switch number {
        case 0: registers.rdi = value
        case 1: registers.rsi = value
        case 2: registers.rdx = value
        case 3: registers.rcx = value
        case 4: registers.r8 = value
        case 5: registers.r9 = value
        default: panic("argument \(number) of a system call is in no register")
        }
        #elseif arch(arm64)
        switch number {
        case 0: registers.x.0 = value
        case 1: registers.x.1 = value
        case 2: registers.x.2 = value
        case 3: registers.x.3 = value
        case 4: registers.x.4 = value
        case 5: registers.x.5 = value
        case 6: registers.x.6 = value
        case 7: registers.x.7 = value
        default: panic("argument \(number) of a system call is in no register")
        }
        #elseif arch(riscv64)
        switch number {
        case 0: registers.a.0 = value
        case 1: registers.a.1 = value
        case 2: registers.a.2 = value
        case 3: registers.a.3 = value
        case 4: registers.a.4 = value
        case 5: registers.a.5 = value
        case 6: registers.a.6 = value
        case 7: registers.a.7 = value
        default: panic("argument \(number) of a system call is in no register")
        }
        #endif
    }

    /// Every register of `new`, for `sigreturn` and `ptrace`. `EINVAL`, and nothing changed,
    /// where `new` has what a program may not set. What the frame says of the trap itself,
    /// and amd64's %fs, %gs, %es and %ds, which a program loads for itself, stay.
    public mutating func setRegisters(_ new: borrowing TrapFrame) throws(Errno) {
        #if arch(x86_64)
        guard AMD64UserRules.accepts(code: new.cs, stack: new.ss),
              let flags = AMD64UserRules.flags(new.rflags, over: registers.rflags) else { throw .EINVAL }
        registers.rdi = new.rdi; registers.rsi = new.rsi; registers.rdx = new.rdx; registers.rcx = new.rcx
        registers.r8 = new.r8; registers.r9 = new.r9; registers.rax = new.rax; registers.rbx = new.rbx
        registers.rbp = new.rbp; registers.r10 = new.r10; registers.r11 = new.r11; registers.r12 = new.r12
        registers.r13 = new.r13; registers.r14 = new.r14; registers.r15 = new.r15
        registers.rip = new.rip; registers.rsp = new.rsp; registers.rflags = flags
        #elseif arch(arm64)
        guard let state = ARM64UserRules.state(new.spsr, over: registers.spsr) else { throw .EINVAL }
        registers.x = new.x; registers.lr = new.lr; registers.sp = new.sp; registers.elr = new.elr
        registers.spsr = state
        #elseif arch(riscv64)
        guard let status = RISCV64UserRules.status(new.sstatus, over: registers.sstatus) else { throw .EINVAL }
        registers.ra = new.ra; registers.sp = new.sp; registers.gp = new.gp; registers.tp = new.tp
        registers.t = new.t; registers.s = new.s; registers.a = new.a; registers.sepc = new.sepc
        registers.sstatus = status
        #endif
        markFull()
    }

    /// What a new program starts with: all zero, but for where it begins, its stack and its
    /// first argument.
    public mutating func start(at entry: UInt64, stack: UInt64, argument: UInt64 = 0) {
        var new = TrapFrame()
        #if arch(x86_64)
        new.rip = entry
        new.rsp = stack
        new.rdi = argument
        new.rflags = AMD64UserRules.initialFlags
        new.cs = AMD64UserRules.codeSelector
        new.ss = AMD64UserRules.stackSelector
        #elseif arch(arm64)
        new.elr = entry
        new.sp = stack
        new.x.0 = argument
        new.spsr = ARM64UserRules.initialState
        #elseif arch(riscv64)
        new.sepc = entry
        new.sp = stack
        new.a.0 = argument
        new.sstatus = RISCV64UserRules.initialStatus(from: riscv_read_status())
        #endif
        registers = new
        markFull()
    }

    /// The frame that a fork's parent took with `copy`, in the child's place.
    public mutating func adopt(_ other: borrowing UserFrame) {
        registers = other.registers
        markFull()
    }
}

/// Where the frame of a program is on the stack that ends at `stackTop`, however it came.
func userFrameAddress(stackTop: UInt64) -> UInt64 {
    #if arch(riscv64)
    // trap.S has a frame record above the frame, and keeps sp aligned.
    stackTop - 16 - (UInt64(FRAME_SIZE) + 16)
    #else
    stackTop - 16 - UInt64(FRAME_SIZE)
    #endif
}

extension UserFrame {
    /// The frame at the top of a thread's stack. For `core`, which lends it to the running
    /// thread alone, and to nobody twice.
    @unsafe public static func pointer(stackTop: UInt64) -> UnsafeMutablePointer<UserFrame> {
        // Sound: the caller gives a stack of a thread, whose top is kept for this.
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(userFrameAddress(stackTop: stackTop)))!
            .assumingMemoryBound(to: UserFrame.self)
    }
}

/// What a thread keeps free at the top of its stack for the frame of its program.
public var userFrameReserve: UInt64 { UInt64(USER_FRAME_RESERVE) }
