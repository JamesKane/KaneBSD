// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import ArchC
import Core
import KernelFoundation
import Processes
import Signals

// The kernel's form of the frames: delivery, `sigreturn` and the signals of traps, for a
// FreeBSD program's `ProgramFormat` (docs/lld/process-lifecycle.md, Delivery).

/// The memory of the running thread's program. It holds the thread's context while it does,
/// since the frame's writers take none, and a use of the space.
private struct ProgramMemory: FrameMemory, ~Copyable {
    let space: Use<AddressSpace>
    var context: Sleepable

    mutating func write(_ bytes: RawSpan, to address: UInt64) throws(Errno) {
        try space.object.copyOut(bytes, to: try UserRange(UInt(address), count: bytes.byteCount), &context)
    }

    mutating func read(into bytes: inout MutableRawSpan, from address: UInt64) throws(Errno) {
        try space.object.copyIn(try UserRange(UInt(address), count: bytes.byteCount), into: &bytes, &context)
    }

    /// Ends the use, and gives the context back.
    consuming func finish() -> Sleepable {
        var context = context
        space.end(&context)
        return context
    }
}

// MARK: The registers

#if arch(x86_64)
private typealias Registers = AMD64Registers

private func registers(_ frame: TrapFrame, _ state: borrowing UserRegisters) -> Registers {
    var r = Registers()
    r.rdi = frame.rdi; r.rsi = frame.rsi; r.rdx = frame.rdx; r.rcx = frame.rcx; r.r8 = frame.r8; r.r9 = frame.r9
    r.rax = frame.rax; r.rbx = frame.rbx; r.rbp = frame.rbp; r.r10 = frame.r10; r.r11 = frame.r11
    r.r12 = frame.r12; r.r13 = frame.r13; r.r14 = frame.r14; r.r15 = frame.r15
    r.rip = frame.rip; r.cs = frame.cs; r.rflags = frame.rflags; r.rsp = frame.rsp; r.ss = frame.ss
    // Only an exception's: a system call or an interrupt has no number of FreeBSD's.
    r.trapNumber = UInt32(truncatingIfNeeded: AMD64Faults.trapNumber(vector: frame.trapno))
    r.address = frame.trapno == 14 ? frame.addr : 0
    r.error = frame.err
    let selectors = state.selectors
    r.ds = selectors.ds; r.es = selectors.es; r.fs = selectors.fs; r.gs = selectors.gs
    r.fsBase = state.fsBase
    r.gsBase = state.gsBase
    return r
}

private func set(_ r: Registers, in frame: inout TrapFrame) {
    frame.rdi = r.rdi; frame.rsi = r.rsi; frame.rdx = r.rdx; frame.rcx = r.rcx; frame.r8 = r.r8
    frame.r9 = r.r9; frame.rax = r.rax; frame.rbx = r.rbx; frame.rbp = r.rbp; frame.r10 = r.r10
    frame.r11 = r.r11; frame.r12 = r.r12; frame.r13 = r.r13; frame.r14 = r.r14; frame.r15 = r.r15
    frame.rip = r.rip; frame.cs = r.cs; frame.rflags = r.rflags; frame.rsp = r.rsp; frame.ss = r.ss
}
#elseif arch(arm64)
private typealias Registers = ARM64Registers

private func registers(_ frame: TrapFrame, _ state: borrowing UserRegisters) -> Registers {
    var r = Registers()
    let x = frame.x
    r.x = [x.0, x.1, x.2, x.3, x.4, x.5, x.6, x.7, x.8, x.9, x.10, x.11, x.12, x.13, x.14, x.15, x.16, x.17,
           x.18, x.19, x.20, x.21, x.22, x.23, x.24, x.25, x.26, x.27, x.28, x.29]
    r.lr = frame.lr; r.sp = frame.sp; r.elr = frame.elr; r.spsr = frame.spsr
    return r
}

private func set(_ r: Registers, in frame: inout TrapFrame) {
    frame.x = (r.x[0], r.x[1], r.x[2], r.x[3], r.x[4], r.x[5], r.x[6], r.x[7], r.x[8], r.x[9], r.x[10], r.x[11],
               r.x[12], r.x[13], r.x[14], r.x[15], r.x[16], r.x[17], r.x[18], r.x[19], r.x[20], r.x[21], r.x[22],
               r.x[23], r.x[24], r.x[25], r.x[26], r.x[27], r.x[28], r.x[29])
    frame.lr = r.lr; frame.sp = r.sp; frame.elr = r.elr; frame.spsr = r.spsr
}
#elseif arch(riscv64)
private typealias Registers = RISCV64Registers

/// `sstatus.FS`.
private var floatingStatus: UInt64 { 3 << 13 }

private func registers(_ frame: TrapFrame, _ state: borrowing UserRegisters) -> Registers {
    var r = Registers()
    r.ra = frame.ra; r.sp = frame.sp; r.gp = frame.gp; r.tp = frame.tp
    let t = frame.t, s = frame.s, a = frame.a
    r.t = [t.0, t.1, t.2, t.3, t.4, t.5, t.6]
    r.s = [s.0, s.1, s.2, s.3, s.4, s.5, s.6, s.7, s.8, s.9, s.10, s.11]
    r.a = [a.0, a.1, a.2, a.3, a.4, a.5, a.6, a.7]
    r.sepc = frame.sepc; r.sstatus = frame.sstatus
    return r
}

private func set(_ r: Registers, in frame: inout TrapFrame) {
    frame.ra = r.ra; frame.sp = r.sp; frame.gp = r.gp; frame.tp = r.tp
    frame.t = (r.t[0], r.t[1], r.t[2], r.t[3], r.t[4], r.t[5], r.t[6])
    frame.s = (r.s[0], r.s[1], r.s[2], r.s[3], r.s[4], r.s[5], r.s[6], r.s[7], r.s[8], r.s[9], r.s[10], r.s[11])
    frame.a = (r.a[0], r.a[1], r.a[2], r.a[3], r.a[4], r.a[5], r.a[6], r.a[7])
    frame.sepc = r.sepc; frame.sstatus = r.sstatus
}
#endif

/// Puts `new` into the running thread's frame. It is what the frame had, or passed the checks.
private func enter(_ new: Registers) {
    withUserFrame { frame in
        var all = frame.all
        set(new, in: &all)
        do throws(Errno) {
            try frame.setRegisters(all)
        } catch {
            panic("a signal's registers are not the program's to set")
        }
    }
}

// MARK: Delivery

/// `ISA`'s `MINSIGSTKSZ`, for `sigaltstack`.
public var minimumSignalStack: UInt64 {
    #if arch(x86_64)
    AMD64Layout.__MINSIGSTKSZ
    #elseif arch(arm64)
    ARM64Layout.__MINSIGSTKSZ
    #elseif arch(riscv64)
    RISCV64Layout.__MINSIGSTKSZ
    #endif
}

/// `ProgramFormat.deliver`: stock's `sendsig` and `postsig_done`. Nothing is lent.
public func deliverSignal(_ thread: borrowing ProgramThread, _ taken: TakenSignal, _ context: inout Sleepable) {
    thread.withCaller(&context) { caller, context in deliver(thread, taken, &caller, &context) }
}

/// The same, within a system call, which has its `Caller` lent already.
private func deliver(
    _ thread: borrowing ProgramThread, _ taken: TakenSignal, _ caller: inout Caller, _ context: inout Sleepable
) {
    let delivery = thread.beginDelivery(taken, &context)
    if !writeFrame(delivery, &caller, &context) {
        thread.failDelivery(&context)
        return
    }
    thread.finishDelivery(delivery.info.signal, &context)
}

/// False when the program's memory does not take it, and then no register is changed.
@inline(never) private func writeFrame(
    _ delivery: Delivery, _ caller: inout Caller, _ context: inout Sleepable
) -> Bool {
    let request = FrameRequest(info: delivery.info, action: delivery.action, mask: delivery.mask,
                               stack: delivery.stack, code: delivery.code)
    if delivery.interruptsCall {
        withUserFrame { $0.endRestartedCall(UInt64(Errno.EINTR.rawValue)) }
    }
    let frame = withUserFrame { $0.all }
    var memory = ProgramMemory(space: caller.space.share(), context: consume context)
    var entry: Registers? = nil
    withOwnRegisterState { state in
        let now = registers(frame, state)
        do throws(Errno) {
            #if arch(x86_64)
            entry = try now.writeFrame(
                request, state: state.floatingState, components: UserRegisters.stateComponents, &memory)
            #else
            entry = try now.writeFrame(request, state: state.floatingState, &memory)
            #endif
        } catch {
            entry = nil
        }
    }
    context = memory.finish()
    guard let entry else { return false }
    enter(entry)
    // Stock drops the handler's floating point state on amd64 alone.
    #if arch(x86_64)
    startOwnFloatingState()
    #endif
    return true
}

// MARK: sigreturn

/// `sigreturn`, for the context at `address`: every register that it says, and the mask.
/// **The registers are set** when this returns, so the call sets no result. `EFAULT`,
/// `EINVAL`, `EOPNOTSUPP` and `ENOMEM`, and then the call sets that error, as for any other:
/// on arm64 and riscv64 into the new registers, where a record after the context is wrong.
/// For a selector that is wrong, the handler of `SIGBUS` is entered first, and the call then
/// sets its error in the handler's registers, as stock does.
public func signalReturn(
    _ thread: borrowing ProgramThread, _ caller: inout Caller, at address: UInt64, _ context: inout Sleepable
) throws(Errno) {
    var saved = try UserRegisters()
    copyOwnUserRegisters(into: &saved)
    var memory = ProgramMemory(space: caller.space.share(), context: consume context)
    let result = readFrame(at: address, &saved, &memory)
    context = memory.finish()
    switch result {
    case .refused(let failure):
        if let signal = failure.signal {
            if let taken = thread.forceSignal(signal, entersAtOnce: true, &caller, &context) {
                deliver(thread, taken, &caller, &context)
            }
        }
        throw failure.errno
    case .restored(let registers, let mask, let error):
        setOwnUserRegisters(from: saved)
        enter(registers)
        if let error { throw error }
        thread.setSignalMask(mask, &context)
    }
}

private enum Returned {
    case restored(Registers, SignalSet, Errno?)
    case refused(ReturnFailure)
}

/// What the context says, checked, with the floating point state put into `saved`.
@inline(never) private func readFrame(
    at address: UInt64, _ saved: inout UserRegisters, _ memory: inout ProgramMemory
) -> Returned {
    let now = registers(withUserFrame { $0.all }, saved)
    do throws(ReturnFailure) {
        var state = saved.mutableFloatingState
        #if arch(x86_64)
        let restored = try now.readFrame(
            at: address, state: &state, components: UserRegisters.stateComponents, &memory)
        #else
        let restored = try now.readFrame(at: address, state: &state, &memory)
        #endif
        var new = restored.registers
        #if arch(x86_64)
        do throws(Errno) {
            try saved.setBases(fs: new.fsBase, gs: new.gsBase)
        } catch {
            panic("a base that was checked is refused")
        }
        #elseif arch(riscv64)
        // The kernel's own affair, whatever the frame says: the state is loaded from the area.
        new.sstatus = new.sstatus & ~floatingStatus | now.sstatus & floatingStatus
        #endif
        return .restored(new, restored.mask, restored.error)
    } catch {
        return .refused(error)
    }
}

// MARK: Traps

/// `ProgramFormat.trapped`: the signal of a trap, or of a fault that was refused, and its
/// handler entered at once, as stock's `trapsignal`. Nothing is lent.
public func programTrapSignal(
    _ thread: borrowing ProgramThread, _ trap: Trap, _ refusal: FaultRefusal?, _ context: inout Sleepable
) {
    guard let info = signal(of: trap, refusal) else { return }
    let taken = thread.withCaller(&context) { caller, context in
        thread.forceSignal(info, entersAtOnce: true, &caller, &context)
    }
    if let taken { deliverSignal(thread, taken, &context) }
}

#if arch(x86_64)
private func signal(of trap: Trap, _ refusal: FaultRefusal?) -> SignalInfo? {
    let frame = withUserFrame { $0.all }
    func exception(_ vector: UInt32) -> SignalInfo { AMD64Faults.signal(vector: vector, pc: frame.rip) }
    switch trap {
    case .page(let fault):
        return refusal.map { AMD64Faults.signal(refused: $0, at: fault.address) }
    case .arithmetic:
        // What the x87 unit and SSE have raised says which it was.
        return withOwnRegisterState { state in
            let words = state.floatingState
            return AMD64Faults.signal(
                vector: frame.trapno, pc: frame.rip, control: UInt16(truncatingIfNeeded: words[0]),
                status: UInt16(truncatingIfNeeded: words[0] >> 16), mxcsr: UInt32(truncatingIfNeeded: words[3]))
        }
    case .singleStep: return exception(1)
    case .breakpoint: return exception(3)
    case .illegalInstruction: return exception(6)
    case .alignment: return exception(17)
    case .unknown(let code, _): return exception(UInt32(truncatingIfNeeded: code))
    default: return nil
    }
}
#elseif arch(arm64)
private func signal(of trap: Trap, _ refusal: FaultRefusal?) -> SignalInfo? {
    let frame = withUserFrame { $0.all }
    switch trap {
    case .systemCall, .interrupt: return nil
    case .page(let fault):
        return refusal.map { ARM64Faults.signal(refused: $0, syndrome: frame.esr, far: fault.address) }
    default: return ARM64Faults.signal(syndrome: frame.esr, far: frame.far, pc: frame.elr, sp: frame.sp)
    }
}
#elseif arch(riscv64)
private func signal(of trap: Trap, _ refusal: FaultRefusal?) -> SignalInfo? {
    let frame = withUserFrame { $0.all }
    switch trap {
    case .systemCall, .interrupt: return nil
    case .page(let fault):
        return refusal.map { RISCV64Faults.signal(refused: $0, cause: frame.scause, value: fault.address) }
    default: return RISCV64Faults.signal(cause: frame.scause, pc: frame.sepc)
    }
}
#endif
#endif
