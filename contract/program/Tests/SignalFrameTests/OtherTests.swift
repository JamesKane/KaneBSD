// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Core
import Signals
import Testing
@testable import SignalFrame

private typealias A = ARM64Layout
private typealias R = RISCV64Layout

private func arm64() -> ARM64Registers {
    var r = ARM64Registers()
    for index in r.x.indices { r.x[index] = UInt64(index) + 100 }
    r.lr = 1; r.sp = Memory.base + 0x1f000; r.elr = 0x40_1000; r.spsr = 0x2000_0000
    return r
}

private func riscv64() -> RISCV64Registers {
    var r = RISCV64Registers()
    r.ra = 1; r.gp = 2; r.tp = 3; r.sp = Memory.base + 0x1f000; r.sepc = 0x40_1000; r.sstatus = 0x2020
    for index in r.t.indices { r.t[index] = UInt64(index) + 10 }
    for index in r.s.indices { r.s[index] = UInt64(index) + 20 }
    for index in r.a.indices { r.a[index] = UInt64(index) + 40 }
    return r
}

private let arm64State = (0..<66).map { $0 < 64 ? UInt64($0) &* 0x0101_0101_0101_0101 : UInt64($0 - 63) }
private let riscv64State = (0..<33).map { UInt64($0) + 500 }

private struct ARM {
    var memory = Memory()
    var entry = ARM64Registers()
    var context: UInt64 { entry.x[2] }
    var machine: UInt64 { context + A.__ucontext.uc_mcontext }
}

private func written(_ request: FrameRequest, _ now: ARM64Registers) throws -> ARM {
    var result = ARM()
    result.entry = try now.writeFrame(request, state: arm64State.span, &result.memory)
    return result
}

private struct RISC {
    var memory = Memory()
    var entry = RISCV64Registers()
    var context: UInt64 { entry.a[2] }
    var machine: UInt64 { context + R.__ucontext.uc_mcontext }
}

private func written(_ request: FrameRequest, _ now: RISCV64Registers) throws -> RISC {
    var result = RISC()
    result.entry = try now.writeFrame(request, state: riscv64State.span, &result.memory)
    return result
}

private func read(_ memory: inout Memory, _ context: UInt64, _ now: ARM64Registers) -> Int64 {
    var area = arm64State
    var span = area.mutableSpan
    return errno { () throws(ReturnFailure) -> Restored<ARM64Registers> in
        try now.readFrame(at: context, state: &span, &memory)
    }
}

private func read(_ memory: inout Memory, _ context: UInt64, _ now: RISCV64Registers) -> Int64 {
    var area = riscv64State
    var span = area.mutableSpan
    return errno { () throws(ReturnFailure) -> Restored<RISCV64Registers> in
        try now.readFrame(at: context, state: &span, &memory)
    }
}

private func sizes(_ isa: String, _ frame: UInt64, _ context: UInt64, _ machine: UInt64, _ info: UInt64) throws {
    #expect(try number(isa, "F layout sizes", "sigframe") == Int64(frame))
    #expect(try number(isa, "F layout sizes", "ucontext") == Int64(context))
    #expect(try number(isa, "F layout sizes", "mcontext") == Int64(machine))
    #expect(try number(isa, "F layout sizes", "siginfo") == Int64(info))
}

@Test func arm64FrameIsStocks() throws {
    let now = arm64()
    let w = try written(request(), now)
    let frame = w.entry.sp
    try sizes("arm64", A.sigframe.size, A.__ucontext.size, A.__mcontext.size, A.__siginfo.size)
    #expect(try number("arm64", "F layout frame", "sp") == 0)
    #expect(try number("arm64", "F layout frame", "align") == Int64(frame % 16))
    #expect(try number("arm64", "F layout frame", "info") == Int64(w.entry.x[1] - frame))
    #expect(try number("arm64", "F layout frame", "context") == Int64(w.context - frame))
    #expect(w.entry.x[0] == 30 && w.entry.x[8] == 0x1234_5678 && w.entry.elr == 0x9000)

    let c = "F arm64 context"
    let records = w.memory.word(w.machine + A.__mcontext.mc_ptr)
    #expect(try number("arm64", c, "flags") == Int64(w.memory.word(w.machine + A.__mcontext.mc_flags, 4)))
    #expect(try number("arm64", c, "ptr-after-frame") == Int64(records - frame - A.sigframe.size))
    #expect(try number("arm64", c, "below-sp") == Int64(now.sp - records))
    let flags = w.machine + A.__mcontext.mc_fpregs + A.fpregs.fp_flags
    #expect(try number("arm64", c, "fpflags") == Int64(w.memory.word(flags, 4)))
    #expect(try number("arm64", "F arm64 end", "id") == Int64(w.memory.word(records, 4)))
    #expect(try number("arm64", "F arm64 end", "size") == Int64(w.memory.word(records + 4, 4)))
}

@Test func riscv64FrameIsStocks() throws {
    let now = riscv64()
    let w = try written(request(), now)
    let frame = w.entry.sp
    try sizes("riscv64", R.sigframe.size, R.__ucontext.size, R.__mcontext.size, R.__siginfo.size)
    #expect(try number("riscv64", "F layout frame", "sp") == 0)
    #expect(try number("riscv64", "F layout frame", "align") == Int64(frame % 16))
    #expect(try number("riscv64", "F layout frame", "info") == Int64(w.entry.a[1] - frame))
    #expect(try number("riscv64", "F layout frame", "context") == Int64(w.context - frame))
    #expect(w.entry.a[0] == 30 && w.entry.sepc == 0x1234_5678 && w.entry.ra == 0x9000)

    let c = "F riscv64 context"
    let records = w.memory.word(w.machine + R.__mcontext.mc_ptr)
    #expect(try number("riscv64", c, "flags") == Int64(w.memory.word(w.machine + R.__mcontext.mc_flags, 4)))
    #expect(try number("riscv64", c, "ptr-after-frame") == Int64(records - frame - R.sigframe.size))
    #expect(try number("riscv64", c, "below-sp") == Int64(now.sp - records))
    let flags = w.machine + R.__mcontext.mc_fpregs + R.fpregs.fp_flags
    #expect(try number("riscv64", c, "fpflags") == Int64(w.memory.word(flags, 4)))
    #expect(try number("riscv64", "F riscv64 end", "id") == Int64(w.memory.word(records, 4)))
    #expect(try number("riscv64", "F riscv64 end", "size") == Int64(w.memory.word(records + 4, 4)))
}

@Test func arm64ReturnPutsEveryRegisterBack() throws {
    let now = arm64()
    var w = try written(request(), now)
    var area = [UInt64](repeating: 0, count: 66)
    var span = area.mutableSpan
    let restored = try w.entry.readFrame(at: w.context, state: &span, &w.memory)
    for index in now.x.indices { #expect(restored.registers.x[index] == now.x[index]) }
    let r = restored.registers
    #expect(r.lr == now.lr && r.sp == now.sp && r.elr == now.elr && r.spsr == now.spsr)
    #expect(restored.error == nil && area == arm64State)
}

@Test func riscv64ReturnPutsEveryRegisterBack() throws {
    let now = riscv64()
    var w = try written(request(), now)
    var area = [UInt64](repeating: 0, count: 33)
    var span = area.mutableSpan
    var handler = w.entry
    // `tp` is not restored.
    handler.tp = 77
    let restored = try handler.readFrame(at: w.context, state: &span, &w.memory)
    let r = restored.registers
    for index in now.t.indices { #expect(r.t[index] == now.t[index]) }
    for index in now.s.indices { #expect(r.s[index] == now.s[index]) }
    for index in now.a.indices { #expect(r.a[index] == now.a[index]) }
    #expect(r.ra == now.ra && r.sp == now.sp && r.gp == now.gp && r.sepc == now.sepc && r.sstatus == now.sstatus)
    #expect(r.tp == 77 && restored.error == nil && area == riscv64State)
}

@Test func arm64ForgedContexts() throws {
    let status = A.__mcontext.mc_gpregs + A.gpregs.gp_spsr
    for (name, bits) in [("el1", UInt64(5)), ("aarch32", 0x10), ("daif", 0x80)] {
        var w = try written(request(), arm64())
        w.memory.set(w.machine + status, w.memory.word(w.machine + status) | bits)
        #expect(try read(&w.memory, w.context, w.entry) == number("arm64", "F forged \(name)", "errno"), "\(name)")
    }
    var w = try written(request(), arm64())
    #expect(try read(&w.memory, 0, w.entry) == number("arm64", "F forged unreadable", "errno"))
    // The records: after the registers, and each wrong one is an error.
    for (pointer, expected) in [(UInt64(2), Errno.EINVAL), (8, .EFAULT), (w.context, .EINVAL)] {
        var memory = w.memory
        memory.set(w.machine + A.__mcontext.mc_ptr, pointer)
        var area = arm64State
        var span = area.mutableSpan
        let restored = try w.entry.readFrame(at: w.context, state: &span, &memory)
        #expect(restored.error == expected)
    }
}

@Test func riscv64ForgedContexts() throws {
    let status = R.__mcontext.mc_gpregs + R.gpregs.gp_sstatus
    for (name, bits) in [("spp", UInt64(0x100)), ("sum", 1 << 18), ("sie", 2)] {
        var w = try written(request(), riscv64())
        w.memory.set(w.machine + status, w.memory.word(w.machine + status) ^ bits)
        #expect(try read(&w.memory, w.context, w.entry) == number("riscv64", "F forged \(name)", "errno"), "\(name)")
    }
    var w = try written(request(), riscv64())
    #expect(try read(&w.memory, 0, w.entry) == number("riscv64", "F forged unreadable", "errno"))
}

@Test func otherAlternateStacks() throws {
    let stack = AlternateStack(address: Memory.base + 0x1000, size: 65536)
    let top = stack.address + stack.size
    let asked = request(flags: .information | .onStack, stack: stack)
    let a = try written(asked, arm64())
    #expect(try Int64(top - a.entry.sp) == number("arm64", "F stack handler 1 on 1", "top-distance"))
    let r = try written(asked, riscv64())
    #expect(try Int64(top - r.entry.sp) == number("riscv64", "F stack handler 1 on 1", "top-distance"))
}

private func check(_ isa: String, _ name: String, _ info: SignalInfo) throws {
    let line = "F fault \(name)"
    #expect(try Int64(info.signal.rawValue) == number(isa, line, "sig"), "\(isa) \(name)")
    #expect(try Int64(info.code.rawValue) == number(isa, line, "code"), "\(isa) \(name)")
    #expect(try Int64(info.reason) == number(isa, line, "trapno"), "\(isa) \(name)")
}

@Test func arm64FaultsAreStocks() throws {
    let abort: UInt64 = 0x24 << 26
    try check("arm64", "null", ARM64Faults.signal(refused: .notMapped, syndrome: abort, far: 16))
    try check("arm64", "read-only", ARM64Faults.signal(refused: .forbidden, syndrome: abort, far: 16))
    try check("arm64", "beyond-end", ARM64Faults.signal(refused: .noPage, syndrome: abort, far: 16))
    try check("arm64", "kernel", ARM64Faults.signal(refused: .notMapped, syndrome: abort, far: 16))
    try check("arm64", "illegal", ARM64Faults.signal(syndrome: 0, far: 0, pc: 16, sp: 0))
    try check("arm64", "breakpoint", ARM64Faults.signal(syndrome: 0x3c << 26, far: 0, pc: 16, sp: 0))
    try check("arm64", "privileged", ARM64Faults.signal(syndrome: 0, far: 0, pc: 16, sp: 0))
}

@Test func riscv64FaultsAreStocks() throws {
    try check("riscv64", "null", RISCV64Faults.signal(refused: .notMapped, cause: 13, value: 16))
    try check("riscv64", "read-only", RISCV64Faults.signal(refused: .forbidden, cause: 15, value: 16))
    try check("riscv64", "beyond-end", RISCV64Faults.signal(refused: .noPage, cause: 13, value: 16))
    try check("riscv64", "kernel", RISCV64Faults.signal(refused: .notMapped, cause: 13, value: 16))
    try check("riscv64", "illegal", RISCV64Faults.signal(cause: 2, pc: 16))
    try check("riscv64", "breakpoint", RISCV64Faults.signal(cause: 3, pc: 16))
    try check("riscv64", "privileged", RISCV64Faults.signal(cause: 2, pc: 16))
}
