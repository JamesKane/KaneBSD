// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Signals

/// The registers that an `mcontext` of riscv64 has.
public struct RISCV64Registers: BitwiseCopyable, Sendable {
    public var ra: UInt64 = 0, sp: UInt64 = 0, gp: UInt64 = 0, tp: UInt64 = 0
    public var t = InlineArray<7, UInt64>(repeating: 0)
    public var s = InlineArray<12, UInt64>(repeating: 0)
    public var a = InlineArray<8, UInt64>(repeating: 0)
    public var sepc: UInt64 = 0, sstatus: UInt64 = 0
    public init() {}
}

private typealias L = RISCV64Layout
private typealias M = RISCV64Layout.__mcontext

/// f0 to f31, then fcsr, a word each.
private var registerCount: Int { 32 }
/// `PCB_FP_STARTED`.
private var started: UInt64 { 1 }

extension RISCV64Registers {
    /// Stock's `sendsig`, without the vector extension. `state` is the saved area. Gives the
    /// registers that the handler starts with.
    public func writeFrame<Memory: FrameMemory & ~Copyable>(
        _ request: FrameRequest, state: Span<UInt64>, _ memory: inout Memory
    ) throws(Errno) -> RISCV64Registers {
        let end = (request.alternateTop(sp) ?? sp) &- L.riscv_reg_context.size
        try memory.put(L.RISCV_CTX_MAGIC_END, 4, at: end &+ L.riscv_reg_context.ctx_id)
        try memory.put(L.riscv_reg_context.size, 4, at: end &+ L.riscv_reg_context.ctx_size)
        let frame = (end &- L.sigframe.size) & ~15
        try memory.zero(L.sigframe.size, at: frame)
        let info = frame &+ L.sigframe.sf_si
        try write(request.info, at: info, &memory)
        let context = frame &+ L.sigframe.sf_uc
        try writeContextHeader(request, stackPointer: sp, at: context, stackOffset: L.__ucontext.uc_stack, &memory)
        let mcontext = context &+ L.__ucontext.uc_mcontext
        try writeGeneral(at: mcontext &+ M.mc_gpregs, &memory)
        let floating = mcontext &+ M.mc_fpregs
        // Each register has 16 bytes there, of which the second half is zero.
        for index in 0..<registerCount {
            try memory.put(state[index], at: floating &+ L.fpregs.fp_x &+ UInt64(index * 16))
        }
        try memory.put(state[registerCount], at: floating &+ L.fpregs.fp_fcsr)
        try memory.put(started, 4, at: floating &+ L.fpregs.fp_flags)
        try memory.put(L._MC_FP_VALID, 4, at: mcontext &+ M.mc_flags)
        try memory.put(end, at: mcontext &+ M.mc_ptr)

        var entry = self
        entry.a[0] = UInt64(request.info.signal.rawValue)
        entry.a[1] = info
        entry.a[2] = context
        entry.sepc = request.action.handler
        entry.sp = frame
        entry.ra = request.code
        return entry
    }

    private func writeGeneral<Memory: FrameMemory & ~Copyable>(
        at general: UInt64, _ memory: inout Memory
    ) throws(Errno) {
        try memory.put(ra, at: general &+ L.gpregs.gp_ra)
        try memory.put(sp, at: general &+ L.gpregs.gp_sp)
        try memory.put(gp, at: general &+ L.gpregs.gp_gp)
        try memory.put(tp, at: general &+ L.gpregs.gp_tp)
        for index in t.indices { try memory.put(t[index], at: general &+ L.gpregs.gp_t &+ UInt64(index * 8)) }
        for index in s.indices { try memory.put(s[index], at: general &+ L.gpregs.gp_s &+ UInt64(index * 8)) }
        for index in a.indices { try memory.put(a[index], at: general &+ L.gpregs.gp_a &+ UInt64(index * 8)) }
        try memory.put(sepc, at: general &+ L.gpregs.gp_sepc)
        try memory.put(sstatus, at: general &+ L.gpregs.gp_sstatus)
    }

    /// Stock's `sys_sigreturn` and `set_mcontext`: `tp` stays. The floating point state's
    /// field of `sstatus` is the caller's to decide.
    public func readFrame<Memory: FrameMemory & ~Copyable>(
        at context: UInt64, state: inout MutableSpan<UInt64>, _ memory: inout Memory
    ) throws(ReturnFailure) -> Restored<RISCV64Registers> {
        try probe(context, size: L.__ucontext.size, &memory)
        do throws(Errno) {
            return try restore(at: context, state: &state, &memory)
        } catch {
            throw ReturnFailure(error)
        }
    }

    private func restore<Memory: FrameMemory & ~Copyable>(
        at context: UInt64, state: inout MutableSpan<UInt64>, _ memory: inout Memory
    ) throws(Errno) -> Restored<RISCV64Registers> {
        let mcontext = context &+ L.__ucontext.uc_mcontext
        var new = self
        let general = mcontext &+ M.mc_gpregs
        new.sstatus = try memory.get(at: general &+ L.gpregs.gp_sstatus)
        if RISCV64UserRules.status(new.sstatus, over: sstatus) == nil { throw .EINVAL }
        new.ra = try memory.get(at: general &+ L.gpregs.gp_ra)
        new.sp = try memory.get(at: general &+ L.gpregs.gp_sp)
        new.gp = try memory.get(at: general &+ L.gpregs.gp_gp)
        new.sepc = try memory.get(at: general &+ L.gpregs.gp_sepc)
        for index in t.indices { new.t[index] = try memory.get(at: general &+ L.gpregs.gp_t &+ UInt64(index * 8)) }
        for index in s.indices { new.s[index] = try memory.get(at: general &+ L.gpregs.gp_s &+ UInt64(index * 8)) }
        for index in a.indices { new.a[index] = try memory.get(at: general &+ L.gpregs.gp_a &+ UInt64(index * 8)) }
        if try memory.get(4, at: mcontext &+ M.mc_flags) & L._MC_FP_VALID != 0 {
            let floating = mcontext &+ M.mc_fpregs
            for index in 0..<registerCount {
                state[index] = try memory.get(at: floating &+ L.fpregs.fp_x &+ UInt64(index * 16))
            }
            state[registerCount] = try memory.get(at: floating &+ L.fpregs.fp_fcsr)
        }
        var restored = Restored(registers: new, mask: try readMask(context, &memory))
        restored.error = records(from: try memory.get(at: mcontext &+ M.mc_ptr), &memory)
        return restored
    }

    private func records<Memory: FrameMemory & ~Copyable>(from address: UInt64, _ memory: inout Memory) -> Errno? {
        if address == 0 { return nil }
        if address % 4 != 0 { return .EINVAL }
        do throws(Errno) {
            let record = try memory.get(8, at: address)
            return record & 0xffff_ffff == L.RISCV_CTX_MAGIC_END ? nil : .EINVAL
        } catch {
            return error
        }
    }
}
