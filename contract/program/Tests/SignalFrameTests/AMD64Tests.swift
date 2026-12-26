// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Signals
import Testing
@testable import SignalFrame

private typealias L = AMD64Layout
private typealias M = AMD64Layout.__mcontext

/// x87, SSE and AVX, and an area as long as the machine's that was recorded.
private let components: UInt64 = 7
private let stateWords = (512 + 1928) / 8

private func registers() -> AMD64Registers {
    var r = AMD64Registers()
    r.rdi = 1; r.rsi = 2; r.rdx = 3; r.rcx = 4; r.r8 = 5; r.r9 = 6; r.rax = 7; r.rbx = 8; r.rbp = 9; r.r10 = 10
    r.r11 = 11; r.r12 = 12; r.r13 = 13; r.r14 = 14; r.r15 = 15
    r.rip = 0x40_1000; r.cs = 0x43; r.ss = 0x3b; r.rflags = 0x246 | 0x400 | 0x100; r.rsp = Memory.base + 0x1f000
    r.ds = 0x3b; r.es = 0x3b; r.fs = 0x13; r.gs = 0x1b; r.fsBase = 0x20_0000; r.gsBase = 0x30_0000
    return r
}

private func state() -> [UInt64] {
    var state = (0..<stateWords).map { UInt64($0) &* 0x0101_0101_0101_0101 }
    state[0] = 0x37f
    state[3] = 0x1f80 | 0xffff << 32
    state[64] = 7
    for index in 65..<72 { state[index] = 0 }
    return state
}

private struct Written {
    var memory = Memory()
    var entry = AMD64Registers()
    var context: UInt64 { entry.rdx }
    var machine: UInt64 { context + L.__ucontext.uc_mcontext }
}

private func written(_ request: FrameRequest, _ now: AMD64Registers = registers()) throws -> Written {
    var result = Written()
    let area = state()
    result.entry = try now.writeFrame(request, state: area.span, components: components, &result.memory)
    return result
}

private func read(
    _ memory: inout Memory, _ context: UInt64, _ area: inout [UInt64], _ now: AMD64Registers = registers()
) -> Int64 {
    var span = area.mutableSpan
    return errno { () throws(ReturnFailure) -> Restored<AMD64Registers> in
        try now.readFrame(at: context, state: &span, components: components, &memory)
    }
}

@Test func amd64FrameIsStocks() throws {
    let now = registers()
    let w = try written(request(), now)
    let frame = w.entry.rsp
    let sizes = "F layout sizes"
    #expect(try number("amd64", sizes, "sigframe") == Int64(L.sigframe.size))
    #expect(try number("amd64", sizes, "ucontext") == Int64(L.__ucontext.size))
    #expect(try number("amd64", sizes, "mcontext") == Int64(M.size))
    #expect(try number("amd64", sizes, "siginfo") == Int64(L.__siginfo.size))
    // The handler is called from the signal's code, which pushes a word.
    #expect(try number("amd64", "F layout frame", "sp") == -8)
    #expect(try number("amd64", "F layout frame", "align") == Int64(frame % 16))
    #expect(try number("amd64", "F layout frame", "info") == Int64(w.entry.rsi - frame))
    #expect(try number("amd64", "F layout frame", "context") == Int64(w.context - frame))

    #expect(w.entry.rdi == 30 && w.entry.rcx == 0 && w.entry.rip == 0x9000)
    #expect(w.memory.word(frame + L.sigframe.sf_ahu) == 0x1234_5678)
    #expect(w.entry.rflags == now.rflags & ~0x500)

    let c = "F amd64 context"
    #expect(try number("amd64", c, "onstack") == Int64(w.memory.word(w.machine + M.mc_onstack)))
    #expect(try number("amd64", c, "flags") == Int64(w.memory.word(w.machine + M.mc_flags, 4)))
    #expect(try number("amd64", c, "len") == Int64(w.memory.word(w.machine + M.mc_len)))
    #expect(try number("amd64", c, "fpformat") == Int64(w.memory.word(w.machine + M.mc_fpformat)))
    #expect(try number("amd64", c, "ownedfp") == Int64(w.memory.word(w.machine + M.mc_ownedfp)))
    #expect(w.memory.word(w.machine + M.mc_rsp) == now.rsp && w.memory.word(w.machine + M.mc_rax) == now.rax)

    let s = "F amd64 selectors"
    #expect(try number("amd64", s, "cs") == Int64(w.memory.word(w.machine + M.mc_cs)))
    #expect(try number("amd64", s, "ss") == Int64(w.memory.word(w.machine + M.mc_ss)))

    let area = w.memory.word(w.machine + M.mc_xfpustate)
    let length = w.memory.word(w.machine + M.mc_xfpustate_len)
    let x = "F amd64 xsave"
    #expect(try number("amd64", x, "len") == Int64(length))
    #expect(try number("amd64", x, "below-redzone") == (now.rsp - 128 - area - length < 64 ? 1 : 0))
    #expect(try number("amd64", x, "align") == Int64(area % 64))
    #expect(try number("amd64", x, "above-frame") == Int64(area - frame - L.sigframe.size))
    #expect(w.memory.word(area) == components)

    // `uc_stack` of a thread without one, and the mask.
    let stack = w.context + L.__ucontext.uc_stack
    #expect(w.memory.word(stack + L.sigaltstack.ss_flags, 4) == 4 && w.memory.word(stack) == 0)
}

@Test func amd64ReturnPutsEveryRegisterBack() throws {
    var now = registers()
    var w = try written(request(), now)
    var area = [UInt64](repeating: 0, count: stateWords)
    area[3] = 0xffff << 32
    var span = area.mutableSpan
    // What the handler has when it calls sigreturn.
    var handler = w.entry
    handler.rax = 99
    let restored = try handler.readFrame(at: w.context, state: &span, components: components, &w.memory)
    now.trapNumber = 0
    now.fs = handler.fs
    #expect(restored.registers == now)
    #expect(restored.mask == .none && restored.error == nil)
    #expect(area == state())
}

/// The recording's forged contexts, each with stock's error.
@Test func amd64ForgedContexts() throws {
    let cases: [(String, (inout Memory, UInt64) -> Void)] = [
        ("mc-flags", { m, c in m.set(c + M.mc_flags, m.word(c + M.mc_flags, 4) | 0x100, 4) }),
        ("iopl", { m, c in m.set(c + M.mc_rflags, m.word(c + M.mc_rflags) | 0x3000) }),
        ("interrupts", { m, c in m.set(c + M.mc_rflags, m.word(c + M.mc_rflags) & ~0x200) }),
        ("cs-wide", { m, c in m.set(c + M.mc_cs, 0x10043) }),
        ("ss-wide", { m, c in m.set(c + M.mc_ss, 0x1003b) }),
        ("xfpu-long", { m, c in m.set(c + M.mc_xfpustate_len, 1 << 20) }),
        ("xfpu-short", { m, c in m.set(c + M.mc_xfpustate_len, 8) }),
        ("xfpu-gone", { m, c in m.set(c + M.mc_xfpustate, 16) }),
        ("fpformat", { m, c in m.set(c + M.mc_fpformat, 7) }),
        ("ownedfp", { m, c in m.set(c + M.mc_ownedfp, 7) }),
    ]
    for (name, change) in cases {
        var w = try written(request())
        change(&w.memory, w.machine)
        var area = state()
        #expect(try read(&w.memory, w.context, &area) == number("amd64", "F forged \(name)", "errno"), "\(name)")
    }
    var w = try written(request())
    var area = state()
    #expect(try read(&w.memory, 0, &area) == number("amd64", "F forged unreadable", "errno"))
}

/// A selector that is not a program's: `EINVAL`, and stock's `SIGBUS`.
@Test func amd64KernelSelector() throws {
    var w = try written(request())
    for (field, value) in [(M.mc_cs, UInt64(0x20)), (M.mc_ss, 0x28), (M.mc_cs, 0x33)] {
        var memory = w.memory
        memory.set(w.machine + field, value)
        var area = state()
        var span = area.mutableSpan
        do throws(ReturnFailure) {
            _ = try registers().readFrame(at: w.context, state: &span, components: components, &memory)
            Issue.record("accepted \(value)")
        } catch {
            let signal = try #require(error.signal)
            #expect(error.errno == .EINVAL)
            #expect(try words("amd64", "F forged signal")[0] == "\(signal.signal.rawValue)")
            #expect(try Int64(signal.code.rawValue) == number("amd64", "F forged signal", "code"))
            #expect(try Int64(signal.reason) == number("amd64", "F forged signal", "trapno"))
            #expect(signal.address == registers().rip)
        }
    }
    w.memory.set(w.machine + M.mc_cs, 0x43)
}

/// Nothing a frame says makes the kernel fault as it goes back, or lends the program more.
@Test func amd64NoForgedFrameGains() throws {
    var w = try written(request())
    var area = state()
    for field in [M.mc_fsbase, M.mc_gsbase] {
        var memory = w.memory
        memory.set(w.machine + field, 0xffff_8000_0000_0000)
        #expect(read(&memory, w.context, &area) == Int64(Errno.EINVAL.rawValue))
    }
    // MXCSR's bits beyond the CPU's mask, which it would fault on, go.
    let extended = w.memory.word(w.machine + M.mc_xfpustate)
    w.memory.set(w.machine + M.mc_fpstate + 24, 0xffff_ffff, 4)
    #expect(read(&w.memory, w.context, &area) == 0)
    #expect(area[3] & 0xffff_ffff == 0xffff)
    // A component that the CPU does not have.
    w.memory.set(extended, 1 << 40)
    #expect(read(&w.memory, w.context, &area) == Int64(Errno.EINVAL.rawValue))
    // The header's other words are not the program's to say.
    w.memory.set(extended, 7)
    w.memory.set(extended + 8, .max)
    #expect(read(&w.memory, w.context, &area) == 0)
    #expect(area[65] == 0)
}

@Test func amd64NoState() throws {
    var w = try written(request())
    w.memory.set(w.machine + M.mc_ownedfp, L._MC_FPOWNED_NONE)
    var area = state()
    #expect(read(&w.memory, w.context, &area) == 0)
    #expect(area[0] == 0x37f && area[3] == 0x1f80 | 0xffff << 32 && area[10] == 0 && area[64] == 0)
}

@Test func amd64FrameThatCannotBeWritten() {
    var now = registers()
    now.rsp = 4096
    #expect(throws: Errno.EFAULT) { try written(request(), now) }
}

@Test func amd64AlternateStack() throws {
    let stack = AlternateStack(address: Memory.base + 0x1000, size: 65536)
    let w = try written(request(flags: .information | .onStack, stack: stack))
    let top = stack.address + stack.size
    #expect(try Int64(top - (w.entry.rsp - 8)) == number("amd64", "F stack handler 1 on 1", "top-distance"))
    // A thread that is on it goes on below where it is.
    var on = registers()
    on.rsp = stack.address + 0x8000
    let nested = try written(request(flags: .information | .onStack, stack: stack), on)
    #expect(nested.entry.rsp < on.rsp - 128 && nested.entry.rsp > stack.address)
    #expect(nested.memory.word(nested.context + L.__ucontext.uc_stack + L.sigaltstack.ss_flags, 4) == 1)
    #expect(nested.memory.word(nested.machine + M.mc_onstack) == 1)
}

@Test func amd64FaultsAreStocks() throws {
    let refused: [(String, FaultRefusal)] = [
        ("null", .notMapped), ("read-only", .forbidden), ("beyond-end", .noPage), ("kernel", .notMapped),
    ]
    let exceptions: [(String, UInt32)] = [
        ("illegal", 6), ("breakpoint", 3), ("privileged", 13), ("non-canonical", 13), ("divide", 0),
    ]
    var all = refused.map { ($0.0, AMD64Faults.signal(refused: $0.1, at: 16)) }
    all += exceptions.map { ($0.0, AMD64Faults.signal(vector: $0.1, pc: 16)) }
    // Zero divides one, unmasked, in SSE and in the x87 unit.
    all.append(("sse-divide", AMD64Faults.signal(vector: 19, pc: 16, mxcsr: 0x1d80 | 0x04)))
    all.append(("x87-divide", AMD64Faults.signal(vector: 16, pc: 16, control: 0x37b, status: 0x04)))
    for (name, info) in all {
        let line = "F fault \(name)"
        #expect(try Int64(info.signal.rawValue) == number("amd64", line, "sig"), "\(name)")
        #expect(try Int64(info.code.rawValue) == number("amd64", line, "code"), "\(name)")
        #expect(try Int64(info.reason) == number("amd64", line, "trapno"), "\(name)")
    }
}
