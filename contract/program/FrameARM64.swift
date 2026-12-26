// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Signals

/// The registers that an `mcontext` of arm64 has.
public struct ARM64Registers: BitwiseCopyable, Sendable {
    public var x = InlineArray<30, UInt64>(repeating: 0)
    public var lr: UInt64 = 0, sp: UInt64 = 0, elr: UInt64 = 0, spsr: UInt64 = 0
    public init() {}
}

private typealias L = ARM64Layout
private typealias M = ARM64Layout.__mcontext

/// q0 to q31, then FPCR and FPSR, a word each.
private var vectorWords: Int { 64 }
/// `PCB_FP_STARTED`.
private var started: UInt64 { 1 }

extension ARM64Registers {
    /// Stock's `sendsig`, without SVE. `state` is the saved area: the vector registers, FPCR
    /// and FPSR. Gives the registers that the handler starts with: the others, and the
    /// vectors, are as the program had them.
    public func writeFrame<Memory: FrameMemory & ~Copyable>(
        _ request: FrameRequest, state: Span<UInt64>, _ memory: inout Memory
    ) throws(Errno) -> ARM64Registers {
        // Below the stack's top, the records that follow the context, and then the frame.
        let end = (request.alternateTop(sp) ?? sp) &- L.arm64_reg_context.size
        try memory.put(L.ARM64_CTX_END, 4, at: end &+ L.arm64_reg_context.ctx_id)
        try memory.put(L.arm64_reg_context.size, 4, at: end &+ L.arm64_reg_context.ctx_size)
        let frame = (end &- L.sigframe.size) & ~15
        try memory.zero(L.sigframe.size, at: frame)
        let info = frame &+ L.sigframe.sf_si
        try write(request.info, at: info, &memory)
        let context = frame &+ L.sigframe.sf_uc
        try writeContextHeader(request, stackPointer: sp, at: context, stackOffset: L.__ucontext.uc_stack, &memory)
        let mcontext = context &+ L.__ucontext.uc_mcontext
        let general = mcontext &+ M.mc_gpregs
        for index in x.indices { try memory.put(x[index], at: general &+ L.gpregs.gp_x &+ UInt64(index * 8)) }
        try memory.put(lr, at: general &+ L.gpregs.gp_lr)
        try memory.put(sp, at: general &+ L.gpregs.gp_sp)
        try memory.put(elr, at: general &+ L.gpregs.gp_elr)
        try memory.put(spsr, at: general &+ L.gpregs.gp_spsr)
        let floating = mcontext &+ M.mc_fpregs
        try memory.write(state.extracting(0..<vectorWords).bytes, to: floating &+ L.fpregs.fp_q)
        try memory.put(state[vectorWords + 1], 4, at: floating &+ L.fpregs.fp_sr)
        try memory.put(state[vectorWords], 4, at: floating &+ L.fpregs.fp_cr)
        try memory.put(started, 4, at: floating &+ L.fpregs.fp_flags)
        // `_MC_ESR_VALID` is never set: stock looks for its mark where no trap puts it.
        try memory.put(L._MC_FP_VALID, 4, at: mcontext &+ M.mc_flags)
        try memory.put(end, at: mcontext &+ M.mc_ptr)

        var entry = self
        entry.x[0] = UInt64(request.info.signal.rawValue)
        entry.x[1] = info
        entry.x[2] = context
        entry.x[8] = request.action.handler
        entry.sp = frame
        entry.elr = request.code
        return entry
    }

    /// Stock's `sys_sigreturn` and `set_mcontext`. `self` is what the program has now, and
    /// `state` a copy of its saved area.
    public func readFrame<Memory: FrameMemory & ~Copyable>(
        at context: UInt64, state: inout MutableSpan<UInt64>, _ memory: inout Memory
    ) throws(ReturnFailure) -> Restored<ARM64Registers> {
        try probe(context, size: L.__ucontext.size, &memory)
        do throws(Errno) {
            return try restore(at: context, state: &state, &memory)
        } catch {
            throw ReturnFailure(error)
        }
    }

    private func restore<Memory: FrameMemory & ~Copyable>(
        at context: UInt64, state: inout MutableSpan<UInt64>, _ memory: inout Memory
    ) throws(Errno) -> Restored<ARM64Registers> {
        let mcontext = context &+ L.__ucontext.uc_mcontext
        var new = self
        let general = mcontext &+ M.mc_gpregs
        new.spsr = try memory.get(at: general &+ L.gpregs.gp_spsr)
        if ARM64UserRules.state(new.spsr, over: spsr) == nil { throw .EINVAL }
        for index in x.indices { new.x[index] = try memory.get(at: general &+ L.gpregs.gp_x &+ UInt64(index * 8)) }
        new.lr = try memory.get(at: general &+ L.gpregs.gp_lr)
        new.sp = try memory.get(at: general &+ L.gpregs.gp_sp)
        new.elr = try memory.get(at: general &+ L.gpregs.gp_elr)
        if try memory.get(4, at: mcontext &+ M.mc_flags) & L._MC_FP_VALID != 0 {
            let floating = mcontext &+ M.mc_fpregs
            try read(&state, words: 0..<vectorWords, from: floating &+ L.fpregs.fp_q, &memory)
            state[vectorWords] = try memory.get(4, at: floating &+ L.fpregs.fp_cr)
            state[vectorWords + 1] = try memory.get(4, at: floating &+ L.fpregs.fp_sr)
        }
        var restored = Restored(registers: new, mask: try readMask(context, &memory))
        restored.error = records(from: try memory.get(at: mcontext &+ M.mc_ptr), &memory)
        return restored
    }

    /// The records after the context. Without SVE only the end is one.
    private func records<Memory: FrameMemory & ~Copyable>(from address: UInt64, _ memory: inout Memory) -> Errno? {
        if address == 0 { return nil }
        if address % 4 != 0 { return .EINVAL }
        do throws(Errno) {
            let record = try memory.get(8, at: address)
            return record & 0xffff_ffff == L.ARM64_CTX_END ? nil : .EINVAL
        } catch {
            return error
        }
    }
}
