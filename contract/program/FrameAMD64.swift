// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Signals

/// The registers that an `mcontext` of amd64 has.
public struct AMD64Registers: BitwiseCopyable, Equatable, Sendable {
    public var rdi: UInt64 = 0, rsi: UInt64 = 0, rdx: UInt64 = 0, rcx: UInt64 = 0, r8: UInt64 = 0, r9: UInt64 = 0
    public var rax: UInt64 = 0, rbx: UInt64 = 0, rbp: UInt64 = 0, r10: UInt64 = 0, r11: UInt64 = 0
    public var r12: UInt64 = 0, r13: UInt64 = 0, r14: UInt64 = 0, r15: UInt64 = 0
    public var rip: UInt64 = 0, cs: UInt64 = 0, rflags: UInt64 = 0, rsp: UInt64 = 0, ss: UInt64 = 0
    /// Of the trap that brought the program in, which a system call has none of.
    public var trapNumber: UInt32 = 0
    public var address: UInt64 = 0, error: UInt64 = 0
    public var fs: UInt16 = 0, gs: UInt16 = 0, es: UInt16 = 0, ds: UInt16 = 0
    public var fsBase: UInt64 = 0, gsBase: UInt64 = 0
    public init() {}
}

private typealias L = AMD64Layout
private typealias M = AMD64Layout.__mcontext

/// What is below %rsp and a handler may not overwrite.
private var redZone: UInt64 { 128 }
/// FXSAVE's area, and XSAVE's header after it, in words.
private var legacyWords: Int { 64 }
private var headerWords: Int { 8 }

/// The general registers, in the frame's order.
private var generalOffsets: InlineArray<15, UInt64> {
    [M.mc_rdi, M.mc_rsi, M.mc_rdx, M.mc_rcx, M.mc_r8, M.mc_r9, M.mc_rax, M.mc_rbx, M.mc_rbp, M.mc_r10,
     M.mc_r11, M.mc_r12, M.mc_r13, M.mc_r14, M.mc_r15]
}

private func general(_ r: AMD64Registers) -> InlineArray<15, UInt64> {
    [r.rdi, r.rsi, r.rdx, r.rcx, r.r8, r.r9, r.rax, r.rbx, r.rbp, r.r10, r.r11, r.r12, r.r13, r.r14, r.r15]
}

extension AMD64Registers {
    /// Stock's `sendsig`. `state` is what XSAVE saved, or FXSAVE's 512 bytes, and
    /// `components` what XCR0 has, 0 without XSAVE. Gives the registers that the handler
    /// starts with. The floating point state that it starts with is that of a new program.
    public func writeFrame<Memory: FrameMemory & ~Copyable>(
        _ request: FrameRequest, state: Span<UInt64>, components: UInt64, _ memory: inout Memory
    ) throws(Errno) -> AMD64Registers {
        let extendedBytes = components == 0 ? 0 : (state.count - legacyWords) * 8
        var sp = request.alternateTop(rsp) ?? rsp &- redZone
        var extended: UInt64 = 0
        if extendedBytes > 0 {
            sp = (sp &- UInt64(extendedBytes)) & ~63
            extended = sp
        }
        let frame = (sp &- L.sigframe.size) & ~15
        try memory.zero(L.sigframe.size, at: frame)
        try memory.put(request.action.handler, at: frame &+ L.sigframe.sf_ahu)
        let context = frame &+ L.sigframe.sf_uc
        try writeContextHeader(request, stackPointer: rsp, at: context, stackOffset: L.__ucontext.uc_stack, &memory)
        let mcontext = context &+ L.__ucontext.uc_mcontext
        try writeMachine(request, at: mcontext, state: state, components: components, &memory)
        if extended != 0 {
            try memory.put(extended, at: mcontext &+ M.mc_xfpustate)
            try memory.put(UInt64(extendedBytes), at: mcontext &+ M.mc_xfpustate_len)
            try memory.write(state.extracting(legacyWords..<state.count).bytes, to: extended)
            // Every component is told, as stock: XSAVE has written what each has at its
            // start for one that was not used.
            try memory.put(state[legacyWords] | components, at: extended)
        }
        let wantsInfo = request.action.flags.contains(.information)
        let info = frame &+ L.sigframe.sf_si
        if wantsInfo { try write(request.info, at: info, &memory) }

        var entry = self
        entry.rdi = UInt64(request.info.signal.rawValue)
        entry.rsi = wantsInfo ? info : UInt64(bitPattern: Int64(request.info.code.rawValue))
        entry.rdx = context
        entry.rcx = request.info.address
        entry.rsp = frame
        entry.rip = request.code
        // TF and DF.
        entry.rflags &= ~0x500
        return entry
    }

    private func writeMachine<Memory: FrameMemory & ~Copyable>(
        _ request: FrameRequest, at mcontext: UInt64, state: Span<UInt64>, components: UInt64,
        _ memory: inout Memory
    ) throws(Errno) {
        try memory.put(request.stack.holds(rsp) ? 1 : 0, at: mcontext &+ M.mc_onstack)
        let values = general(self), offsets = generalOffsets
        for index in values.indices { try memory.put(values[index], at: mcontext &+ offsets[index]) }
        try memory.put(UInt64(trapNumber), 4, at: mcontext &+ M.mc_trapno)
        try memory.put(UInt64(fs), 2, at: mcontext &+ M.mc_fs)
        try memory.put(UInt64(gs), 2, at: mcontext &+ M.mc_gs)
        try memory.put(address, at: mcontext &+ M.mc_addr)
        let flags = L._MC_HASSEGS | (components != 0 ? L._MC_HASFPXSTATE : 0)
        try memory.put(flags, 4, at: mcontext &+ M.mc_flags)
        try memory.put(UInt64(es), 2, at: mcontext &+ M.mc_es)
        try memory.put(UInt64(ds), 2, at: mcontext &+ M.mc_ds)
        try memory.put(error, at: mcontext &+ M.mc_err)
        try memory.put(rip, at: mcontext &+ M.mc_rip)
        try memory.put(cs, at: mcontext &+ M.mc_cs)
        try memory.put(rflags, at: mcontext &+ M.mc_rflags)
        try memory.put(rsp, at: mcontext &+ M.mc_rsp)
        try memory.put(ss, at: mcontext &+ M.mc_ss)
        try memory.put(M.size, at: mcontext &+ M.mc_len)
        try memory.put(L._MC_FPFMT_XMM, at: mcontext &+ M.mc_fpformat)
        try memory.put(L._MC_FPOWNED_FPU, at: mcontext &+ M.mc_ownedfp)
        try memory.write(state.extracting(0..<legacyWords).bytes, to: mcontext &+ M.mc_fpstate)
        try memory.put(fsBase, at: mcontext &+ M.mc_fsbase)
        try memory.put(gsBase, at: mcontext &+ M.mc_gsbase)
    }

    /// Stock's `sys_sigreturn`, for the context at `context`. `self` is what the program has
    /// now. `state` is a copy of its saved state, which this changes to what the frame says,
    /// and which counts only when this returns.
    public func readFrame<Memory: FrameMemory & ~Copyable>(
        at context: UInt64, state: inout MutableSpan<UInt64>, components: UInt64, _ memory: inout Memory
    ) throws(ReturnFailure) -> Restored<AMD64Registers> {
        try probe(context, size: L.__ucontext.size, &memory)
        var signal: SignalInfo? = nil
        do throws(Errno) {
            return try restore(at: context, state: &state, components: components, signal: &signal, &memory)
        } catch {
            throw ReturnFailure(error, signal: signal)
        }
    }

    private func restore<Memory: FrameMemory & ~Copyable>(
        at context: UInt64, state: inout MutableSpan<UInt64>, components: UInt64, signal: inout SignalInfo?,
        _ memory: inout Memory
    ) throws(Errno) -> Restored<AMD64Registers> {
        let mcontext = context &+ L.__ucontext.uc_mcontext
        var new = self
        let flags = try memory.get(4, at: mcontext &+ M.mc_flags)
        if flags & ~L._MC_FLAG_MASK != 0 { throw .EINVAL }
        new.rflags = try memory.get(at: mcontext &+ M.mc_rflags)
        if AMD64UserRules.flags(new.rflags, over: rflags) == nil { throw .EINVAL }
        new.cs = try memory.get(at: mcontext &+ M.mc_cs)
        new.ss = try memory.get(at: mcontext &+ M.mc_ss)
        new.rip = try memory.get(at: mcontext &+ M.mc_rip)
        if new.cs > 0xffff || new.ss > 0xffff { throw .EINVAL }
        // There are no 32-bit programs: a selector that is not the one of each would fault
        // as the CPU loads it, which stock tells by the same signal.
        if !AMD64UserRules.accepts(code: new.cs, stack: new.ss) {
            var info = SignalInfo(.bus, SignalInfo.Code(rawValue: Int32(L.BUS_OBJERR)))
            info.reason = L.T_PROTFLT
            info.address = new.rip
            signal = info
            throw .EINVAL
        }
        new.fsBase = try memory.get(at: mcontext &+ M.mc_fsbase)
        new.gsBase = try memory.get(at: mcontext &+ M.mc_gsbase)
        // The CPU faults in the kernel as it loads another.
        if !AMD64UserRules.isReachable(new.fsBase) || !AMD64UserRules.isReachable(new.gsBase) { throw .EINVAL }
        try readState(mcontext, flags: flags, state: &state, components: components, &memory)
        var values = general(new)
        let offsets = generalOffsets
        for index in values.indices { values[index] = try memory.get(at: mcontext &+ offsets[index]) }
        new.rdi = values[0]; new.rsi = values[1]; new.rdx = values[2]; new.rcx = values[3]
        new.r8 = values[4]; new.r9 = values[5]; new.rax = values[6]; new.rbx = values[7]; new.rbp = values[8]
        new.r10 = values[9]; new.r11 = values[10]; new.r12 = values[11]; new.r13 = values[12]
        new.r14 = values[13]; new.r15 = values[14]
        new.rsp = try memory.get(at: mcontext &+ M.mc_rsp)
        return Restored(registers: new, mask: try readMask(context, &memory))
    }

    /// Stock's `set_fpcontext` and `fpusetregs`.
    private func readState<Memory: FrameMemory & ~Copyable>(
        _ mcontext: UInt64, flags: UInt64, state: inout MutableSpan<UInt64>, components: UInt64,
        _ memory: inout Memory
    ) throws(Errno) {
        // First, so that a state that cannot be read is told before what it says.
        var extendedBytes: UInt64 = 0
        var extended: UInt64 = 0
        if flags & L._MC_HASFPXSTATE != 0 {
            extendedBytes = try memory.get(at: mcontext &+ M.mc_xfpustate_len)
            if extendedBytes > UInt64((state.count - legacyWords) * 8) { throw .EINVAL }
            extended = try memory.get(at: mcontext &+ M.mc_xfpustate)
            if extendedBytes > 0 {
                _ = try memory.get(1, at: extended)
                _ = try memory.get(1, at: extended &+ extendedBytes &- 1)
            }
        }
        let format = try memory.get(at: mcontext &+ M.mc_fpformat)
        if format == L._MC_FPFMT_NODEV { return }
        if format != L._MC_FPFMT_XMM { throw .EINVAL }
        let owner = try memory.get(at: mcontext &+ M.mc_ownedfp)
        if owner == L._MC_FPOWNED_NONE {
            startState(&state)
            return
        }
        if owner != L._MC_FPOWNED_FPU && owner != L._MC_FPOWNED_PCB { throw .EINVAL }
        // What the CPU can have in MXCSR, which it says in what it saves. A bit beyond it
        // would fault in the kernel as the state is loaded.
        var mask = state[3] >> 32
        if mask == 0 { mask = 0xffbf }
        var used: UInt64 = 0
        if extendedBytes > 0 {
            if extendedBytes < UInt64(headerWords * 8) { throw .EINVAL }
            if components == 0 { throw .EOPNOTSUPP }
            used = try memory.get(at: extended)
            if used & ~components != 0 { throw .EINVAL }
        }
        try read(&state, words: 0..<legacyWords, from: mcontext &+ M.mc_fpstate, &memory)
        state[3] = state[3] & mask | mask << 32
        if components == 0 { return }
        if extendedBytes == 0 {
            // x87 and SSE are what was just put there.
            state[legacyWords] |= 3
            return
        }
        // The header's other words stay zero: XRSTOR faults on what it does not know.
        state[legacyWords] = used
        for index in 1..<headerWords { state[legacyWords + index] = 0 }
        // The last word may be in part the frame's.
        let data = legacyWords + headerWords
        let bytes = Int(extendedBytes) - headerWords * 8
        var rest = state._mutatingExtracting(data..<data + (bytes + 7) / 8)
        var all = rest.mutableBytes
        var span = all._mutatingExtracting(0..<bytes)
        try memory.read(into: &span, from: extended &+ UInt64(headerWords * 8))
    }

    /// The state of a new program, with the CPU's mask for MXCSR kept.
    private func startState(_ state: inout MutableSpan<UInt64>) {
        let mask = state[3] >> 32
        for index in state.indices { state[index] = 0 }
        state[0] = 0x37f
        state[3] = 0x1f80 | mask << 32
    }
}
