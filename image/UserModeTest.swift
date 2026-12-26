// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import Maps
import Processes
import Signals
import Synchronization
import Vfs

// Programs in user mode, and the kernel's copies to and from them (docs/lld/syscall-path.md,
// Tests). Each program has an address space, whose pages its faults make, and its code is
// arch/<isa>/programs.S. A program's system calls are the test's own.
//
// QEMU does not check caches, orders or barriers, and keeps no x87 pointers, so that
// `user_registers_restore` clears them on AMD's CPUs cannot be seen.

/// The threads with numbers from here on are of this test.
var firstUser: Int32 { 2000 }

private var codePage: UInt64 { 0x40_0000 }
private var dataPage: UInt64 { UInt64(USER_DATA) }
/// Not touched until the copier does.
private var lazyPage: UInt64 { 0x42_0000 }
private var readOnlyPage: UInt64 { 0x43_0000 }
/// Never mapped.
private var missingPage: UInt64 { 0x44_0000 }
/// The last page of amd64's user half, for a `syscall` with no address after it.
private var edgePage: UInt64 { 0x7fff_ffff_f000 }
private var bufferStart: UInt64 { 0x50_0000 }
private var bufferPages: Int { 64 }

private enum Kind: UInt64 { case registers = 1, traps, hostile, spin, copier, fork }

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

// MARK: What each program has done

private struct Program: ~Copyable {
    let kind = Atomic<UInt64>(0)
    /// The kernel's address of its data page.
    let data = Atomic<UInt64>(0)
    let root = Atomic<UInt64>(0)
    let space = Atomic<UInt64>(0)
    /// One bit for each thing that was wrong.
    let wrong = Atomic<UInt64>(0)
    let calls = Atomic<UInt64>(0)
    /// The traps, four bits each, in order, but for the single steps.
    let trace = Atomic<UInt64>(0)
    let steps = Atomic<UInt64>(0)
    let boundaries = Atomic<UInt64>(0)
    let done = Atomic<UInt64>(0)
    /// How it exited: 1 by itself, 2 by `SIGKILL`, 3 otherwise.
    let status = Atomic<UInt64>(0)
}

private struct State: ~Copyable {
    let programs = InlineArray<8, Program> { _ in Program() }
}

private let state = Late<State>()

private var rounds: UInt64 { 100 }

private func check(_ slot: Int, _ bit: UInt64, _ isRight: Bool) {
    if !isRight { state.value.programs[slot].wrong.bitwiseOr(1 << bit, ordering: .relaxed) }
}

private func load(_ address: UInt64) -> UInt64 {
    // Sound: the test passes addresses of its own frames, through the kernel's mapping of them.
    unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
}

private func store(_ address: UInt64, _ value: UInt64) {
    // Sound: the same.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
}

private func byte(_ address: UInt64) -> UInt8 {
    // Sound: the same.
    unsafe UnsafePointer<UInt8>(bitPattern: UInt(address))!.pointee
}

private func setByte(_ address: UInt64, _ value: UInt8) {
    // Sound: the same.
    unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!.pointee = value
}

private func data(_ slot: Int, _ offset: Int32) -> UInt64 { state.value.programs[slot].data.load(ordering: .relaxed) + UInt64(offset) }

// MARK: Address spaces

/// A program's space.
private struct Space: ~Copyable {
    let use: Use<AddressSpace>

    init() throws(Errno) {
        // The program's image is at `codePage`, and its heap would end below the buffers.
        use = try AddressSpace.make(MapLayout(
            first: 1, end: AddressSpace.endPage, text: codePage >> 12, heapEnd: 0x60_0000 >> 12))
    }

    /// What `setOwnProgramRoot` takes.
    var rootAddress: UInt64 { use.object.userRoot }
    var spaceAddress: UInt64 { UInt64(use.objectAddress) }
    var isUnused: Bool { use.object.isUnused }

    func map(_ address: UInt64, pages: UInt64 = 1, _ protection: Protection, _ context: inout Sleepable) throws(Errno) {
        _ = try use.object.map(MapRequest(.fixed(address >> 12), pages: pages, protection), &context)
    }

    /// The kernel's address of the frame of a page that it may write, which is made now.
    /// The frame stays the page's: nothing here unmaps it or forks.
    func frame(_ address: UInt64, _ context: inout Sleepable) throws(Errno) -> UInt64 {
        let held = use.object.hold(address, count: 4096, .write, grows: false, &context)
        if held.count != 4096 { throw .EFAULT }
        return withBytes(ofFrame: held.frame(0)) { bytes in
            // Sound: only the address, of a page in the direct map.
            bytes.withUnsafeBytes { UInt64(UInt(bitPattern: $0.baseAddress)) }
        }
    }

    /// Code: `count` bytes of the kernel's at `from`, for a program to run at `address`.
    func load(_ address: UInt64, _ from: UInt64, _ count: Int, _ context: inout Sleepable) throws(Errno) {
        let page = PageSpan(first: address >> 12, count: 1)
        try map(address & ~0xfff, Protection.read.union(.write), &context)
        try use.object.write(bytes(from, count), at: address, &context)
        try use.object.protect(page, Protection.read.union(.execute), &context)
    }

    consuming func end(_ context: inout Sleepable) { use.end(&context) }
}

private func programAddress(_ which: Int32) -> UInt64 {
    // Sound: only the address.
    UInt64(UInt(bitPattern: unsafe user_program(which)))
}

/// Where entry `which` is in a program's memory.
private func entry(_ which: Int32) -> UInt64 { codePage + programAddress(which) - programAddress(0) }

// MARK: What the program's registers hold

private func value(_ slot: Int, _ number: Int) -> UInt64 {
    UInt64(slot + 1) << 56 | UInt64(number) << 8 | UInt64(number + 0x10)
}

private func vectorByte(_ slot: Int, _ number: Int) -> UInt8 { UInt8(truncatingIfNeeded: slot * 37 + number + 1) }

private func control(_ slot: Int) -> (UInt64, UInt64) {
    #if arch(x86_64)
    // Each with its own way of rounding.
    (0x1f80 | UInt64(slot & 3) << 13, 0x37f | UInt64(slot & 3) << 10)
    #elseif arch(arm64)
    (UInt64(slot & 3) << 22, 1 << 27 | UInt64(slot & 0x1f))
    #elseif arch(riscv64)
    (UInt64(slot & 3) << 5 | UInt64(slot & 0x1f), 0)
    #endif
}

/// The data page of a program, before it runs.
private func fill(_ slot: Int) {
    for number in 0..<32 { store(data(slot, 0) + UInt64(number) * 8, value(slot, number)) }
    store(data(slot, USER_DATA_SPIN), 100_000)
    store(data(slot, USER_DATA_POINTER), value(slot, 40))
    store(data(slot, USER_DATA_CONTROL), control(slot).0)
    store(data(slot, USER_DATA_CONTROL_2), control(slot).1)
    store(data(slot, USER_DATA_X87), value(slot, 41) >> 8)
    #if arch(x86_64)
    store(data(slot, USER_DATA_HAS_AVX), amd64_xcr0 >> 2 & 1)
    #endif
    for number in 0..<512 { setByte(data(slot, USER_DATA_VECTORS) + UInt64(number), vectorByte(slot, number)) }
    store(data(slot, USER_DATA_FS), value(slot, 42))
    store(data(slot, USER_DATA_GS), value(slot, 43))
}

/// Whether the frame has in every register what the program put there.
private func registersAreRight(_ slot: Int, _ frame: TrapFrame, call: UInt64, round: UInt64) -> Bool {
    var right = true
    func expect(_ got: UInt64, _ wanted: UInt64) { if got != wanted { right = false } }
    // What the program has added to it: each round one, before the first call.
    func v(_ number: Int) -> UInt64 { value(slot, number) &+ round &+ 1 }
    #if arch(x86_64)
    expect(frame.rdi, v(0)); expect(frame.rsi, v(1)); expect(frame.rdx, v(2))
    // The fourth argument's place has %r10, which `syscall` brought it in.
    expect(frame.rcx, v(9)); expect(frame.r8, v(4)); expect(frame.r9, v(5)); expect(frame.r10, v(9))
    expect(frame.rax, call); expect(frame.rbx, v(7)); expect(frame.rbp, v(8))
    expect(frame.r11, frame.rflags); expect(frame.r12, v(11)); expect(frame.r13, v(12))
    expect(frame.r14, value(slot, 43)); expect(frame.r15, value(slot, 42))
    expect(load(data(slot, USER_DATA_MORE) + 16), v(10))
    // CF, PF, ZF and DF set, AF, SF and OF clear, and interrupts on.
    expect(frame.rflags & 0xed5, 0x645)
    expect(frame.rsp, dataPage); expect(frame.cs, 0x43); expect(frame.ss, 0x3b)
    expect(UInt64(frame.ds), 0x3b); expect(UInt64(frame.es), 0x3b); expect(UInt64(frame.fs), 0x13)
    expect(UInt64(frame.gs), 0x1b)
    #elseif arch(arm64)
    withUnsafeBytes(of: frame.x) { x in
        for number in 0..<30 {
            // Sound: thirty words.
            let got = unsafe x.load(fromByteOffset: number * 8, as: UInt64.self)
            switch number {
            case 8: expect(got, call)
            case 9: expect(got, value(slot, 40))
            case 10: expect(got, control(slot).0)
            case 11: expect(got, control(slot).1)
            case 17: expect(got, 0)
            default: expect(got, v(number))
            }
        }
    }
    expect(frame.lr, v(30)); expect(frame.sp, dataPage)
    // Z and C set, and EL0.
    expect(frame.spsr & 0xf000_03cf, 0x6000_0000)
    #elseif arch(riscv64)
    expect(frame.ra, v(1)); expect(frame.sp, dataPage); expect(frame.gp, v(3)); expect(frame.tp, v(4))
    expect(frame.t.0, call); expect(frame.t.1, v(6)); expect(frame.t.2, v(7)); expect(frame.t.3, v(28))
    expect(frame.t.4, control(slot).0); expect(frame.t.5, v(30)); expect(frame.t.6, 0)
    withUnsafeBytes(of: frame.s) { s in
        for number in 0..<12 {
            // Sound: twelve words: s0 and s1 are x8 and x9, and s2 to s11 x18 to x27.
            expect(unsafe s.load(fromByteOffset: number * 8, as: UInt64.self), v(number < 2 ? 8 + number : 16 + number))
        }
    }
    withUnsafeBytes(of: frame.a) { a in
        for number in 0..<8 {
            // Sound: eight words, x10 to x17.
            expect(unsafe a.load(fromByteOffset: number * 8, as: UInt64.self), v(10 + number))
        }
    }
    #endif
    return right
}

/// The same for what the program stored of the registers that are not in the frame.
private func vectorsAreRight(_ slot: Int) -> Bool {
    var right = true
    #if arch(x86_64)
    // Of each of the sixteen, as much as the program loads: 32 bytes with AVX, and else 16.
    let width = amd64_xcr0 & 4 != 0 ? 32 : 16
    for register in 0..<16 {
        for number in register * 32..<register * 32 + width
        where byte(data(slot, USER_DATA_SEEN) + UInt64(number)) != vectorByte(slot, number) {
            right = false
        }
    }
    if load(data(slot, USER_DATA_MORE)) & 0xffff_ffff != control(slot).0 { right = false }
    if load(data(slot, USER_DATA_MORE) + 4) & 0xffff != control(slot).1 { right = false }
    if load(data(slot, USER_DATA_MORE) + 8) != value(slot, 41) >> 8 { right = false }
    #else
    #if arch(arm64)
    let size = 512
    #else
    let size = 256
    #endif
    for number in 0..<size where byte(data(slot, USER_DATA_SEEN) + UInt64(number)) != vectorByte(slot, number) {
        right = false
    }
    #endif
    return right
}

// MARK: System calls

/// `ProgramFormat.systemCall`.
func userSystemCall(_ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable) -> CallEnding {
    if isCallTest() { return calledSystemCall(thread, &caller, &context) }
    if thread.id >= firstSignaled && thread.id < firstStressed { return signaledSystemCall(thread, &caller, &context) }
    if thread.id >= firstCaller && thread.id < firstStressed { return calledSystemCall(thread, &caller, &context) }
    // A child that fork made has its thread's own number, and is of the one program that forks.
    let isForked = thread.id >= 100_000
    if !isForked && (thread.id < firstUser || thread.id >= firstStressed) {
        panic("a system call of no program of the test's")
    }
    let slot = isForked ? 0 : Int(thread.id - firstUser)
    // What is lent is the thread's own.
    check(slot, 8, caller.thread == thread.id && caller.process.object.serial == thread.process.object.serial
        && caller.contract == .test && caller.file.mostDescriptors > 0 && caller.space.object.userRoot != 0)
    if state.value.programs[slot].kind.load(ordering: .relaxed) == Kind.fork.rawValue {
        return forkCall(thread, slot, &context)
    }
    return answer(slot, &context)
}

private func answer(_ slot: Int, _ context: inout Sleepable) -> CallEnding {
    let frame = withUserFrame { $0.all }
    let call = withUserFrame { $0.callNumber }
    state.value.programs[slot].calls.wrappingAdd(1, ordering: .relaxed)
    check(slot, 0, !isUserAccessOpen())
    #if arch(x86_64)
    // On every CPU that a program runs on: SMEP and SMAP where it has them.
    let has = amd64_cpuid(7, 0).ebx
    let on = cpu_read_cr4()
    check(slot, 14, has >> 7 & 1 <= UInt32(truncatingIfNeeded: on >> 20 & 1))
    check(slot, 15, has >> 20 & 1 <= UInt32(truncatingIfNeeded: on >> 21 & 1))
    #endif
    switch Int32(truncatingIfNeeded: call) {
    case USER_CALL_START:
        // What a new program starts with: nothing of the kernel's, and nothing of another's.
        check(slot, 1, startsClean(frame))
        #if arch(x86_64)
        do throws(Errno) {
            try setUserFsBase(dataPage + UInt64(USER_DATA_FS))
            try setUserGsBase(dataPage + UInt64(USER_DATA_GS))
        } catch {
            check(slot, 2, false)
        }
        var isRefused = false
        do throws(Errno) { try setUserFsBase(0x8000_0000_0000_0000) } catch { isRefused = error == .EINVAL }
        check(slot, 2, isRefused)
        #endif
    case USER_CALL_CHECK, USER_CALL_CHECK_FULL, USER_CALL_CHECK_AGAIN:
        // The first call was the start, and each round makes three.
        let round = (state.value.programs[slot].calls.load(ordering: .relaxed) - 2) / 3
        check(slot, 3, registersAreRight(slot, frame, call: call, round: round))
        check(slot, 4, vectorsAreRight(slot))
        if call == UInt64(USER_CALL_CHECK) {
            // Another thread of this CPU runs meanwhile.
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
        } else if call == UInt64(USER_CALL_CHECK_FULL) {
            changeAndPutBack(slot, round, &context)
        } else if state.value.programs[slot].calls.load(ordering: .relaxed) > 3 * rounds {
            exitProgram(&context)
        }
    case USER_CALL_REPORT:
        // ENOSYS, and the flag that says that it is an error.
        check(slot, 5, withUserFrame { $0.argument(0) == 78 && $0.argument(1) == 1 })
        // Once more: the program makes the call again, with all as it was.
        if state.value.programs[slot].calls.load(ordering: .relaxed) == 2 { withUserFrame { $0.restartSystemCall() } }
    case USER_CALL_DONE:
        return .process(.exited(0))
    case USER_CALL_CLOSED:
        break
    case USER_CALL_UNREACHABLE:
        withUserFrame { $0.setProgramCounter(1 << 63) }
    #if arch(x86_64)
    case USER_CALL_EDGE:
        // As `syscall` left it: the first address past the user half.
        check(slot, 6, frame.rip == 1 << 47)
    #endif
    case USER_CALL_REFUSED:
        check(slot, 7, refusesWhatIsNotTheProgramsToSet())
    case USER_CALL_UNKNOWN:
        withUserFrame { $0.setError(78) }
    default:
        check(slot, 8, false)
        exitProgram(&context)
    }
    return .none
}

/// What a signal frame, `fork` and `sigreturn` do with the registers, to no effect: the next
/// call finds all as it was. Each way marks the frame, so amd64 goes back by `iretq`.
private func changeAndPutBack(_ slot: Int, _ round: UInt64, _ context: inout Sleepable) {
    switch round % 3 {
    case 0:
        // The same value.
        withUserFrame { $0.setArgument(0, $0.argument(0)) }
    case 1:
        withUserFrame { frame in
            let all = frame.all
            do throws(Errno) { try frame.setRegisters(all) } catch { check(slot, 16, false) }
        }
    default:
        let kept = withUserFrame { $0.copy() }
        withUserFrame { frame in
            frame.setArgument(1, 0)
            frame.setStackPointer(0)
            frame.setProgramCounter(0)
        }
        withUserFrame { $0.adopt(kept) }
    }
    if round % 16 != 0 { return }
    do throws(Errno) {
        var registers = try UserRegisters()
        copyOwnUserRegisters(into: &registers)
        resetOwnUserRegisters()
        // Another thread has the CPU with them reset.
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
        setOwnUserRegisters(from: registers)
    } catch {
        check(slot, 16, false)
    }
}

private func startsClean(_ frame: TrapFrame) -> Bool {
    // All zero but the call's number, where it begins, its stack and its argument.
    var expected = TrapFrame()
    #if arch(x86_64)
    expected.rax = UInt64(USER_CALL_START)
    return frame.rbx == 0 && frame.rbp == 0 && frame.rdx == 0 && frame.rsi == 0 && frame.r8 == 0 && frame.r9 == 0
        && frame.r12 == 0 && frame.r13 == 0 && frame.r14 == 0 && frame.r15 == 0 && frame.rsp == dataPage
        && frame.rax == expected.rax
    #elseif arch(arm64)
    expected.x.8 = UInt64(USER_CALL_START)
    return frame.x.1 == 0 && frame.x.8 == expected.x.8 && frame.x.19 == 0 && frame.x.29 == 0 && frame.lr == 0
        && frame.sp == dataPage
    #elseif arch(riscv64)
    expected.t.0 = UInt64(USER_CALL_START)
    return frame.ra == 0 && frame.gp == 0 && frame.tp == 0 && frame.t.0 == expected.t.0 && frame.a.1 == 0
        && frame.s.11 == 0 && frame.sp == dataPage
    #endif
}

private func refuses(_ change: (inout TrapFrame) -> Void) -> Bool {
    withUserFrame { frame in
        let before = frame.all
        var new = before
        change(&new)
        do throws(Errno) {
            try frame.setRegisters(new)
        } catch {
            return error == .EINVAL && frame.programCounter == before.programCounter
        }
        return false
    }
}

private func refusesWhatIsNotTheProgramsToSet() -> Bool {
    #if arch(x86_64)
    // The kernel's code, a data selector of its own, IOPL, and interrupts off.
    refuses { $0.cs = UInt64(AMD64_KERNEL_CS); $0.rip = 0 } && refuses { $0.ss = 0x28; $0.rip = 0 }
        && refuses { $0.rflags |= 0x3000; $0.rip = 0 } && refuses { $0.rflags &= ~0x200; $0.rip = 0 }
    #elseif arch(arm64)
    // EL1, and interrupts off.
    refuses { $0.spsr |= 5; $0.elr = 0 } && refuses { $0.spsr |= 0x80; $0.elr = 0 }
    #elseif arch(riscv64)
    // Back to S-mode, and the program's pages open to the kernel.
    refuses { $0.sstatus |= 1 << 8; $0.sepc = 0 } && refuses { $0.sstatus |= 1 << 18; $0.sepc = 0 }
    #endif
}

// MARK: Traps

private enum Code: UInt64 {
    case read = 1, write, execute, breakpoint, illegal, other, arithmetic, singleStep, alignment
}

private func code(_ trap: Trap) -> Code {
    switch trap {
    case .page(let fault):
        switch fault.wanted {
        case .read: .read
        case .write: .write
        case .execute: .execute
        }
    case .breakpoint: .breakpoint
    case .illegalInstruction: .illegal
    case .arithmetic: .arithmetic
    case .singleStep: .singleStep
    case .alignment: .alignment
    default: .other
    }
}

/// What the program of each kind traps with, in order.
private func expectedTrace(_ kind: Kind) -> UInt64 {
    func trace(_ codes: InlineArray<8, Code?>) -> UInt64 {
        var all: UInt64 = 0
        for index in 0..<8 { if let code = codes[index] { all = all << 4 | code.rawValue } }
        return all
    }
    switch kind {
    case .traps:
        #if arch(x86_64)
        return trace([.illegal, .breakpoint, .read, .other, .write, .execute, .other, .arithmetic])
        #elseif arch(arm64)
        return trace([.illegal, .breakpoint, .read, .illegal, .write, .execute, .illegal, nil])
        #elseif arch(riscv64)
        return trace([.illegal, .breakpoint, .read, .write, .execute, .illegal, nil, nil])
        #endif
    case .hostile:
        #if arch(x86_64)
        return trace([.breakpoint, .illegal, .breakpoint, .other, .other, nil, nil, nil])
        #elseif arch(arm64)
        // A counter that no code can be at, and one that is not aligned.
        return trace([.breakpoint, .execute, .alignment, nil, nil, nil, nil, nil])
        #elseif arch(riscv64)
        return trace([.breakpoint, .execute, .execute, nil, nil, nil, nil, nil])
        #endif
    default:
        return 0
    }
}

/// `ProgramFormat.trapped`.
func userTrapped(_ slot: Int, _ trap: Trap, _ refusal: FaultRefusal?, _ context: inout Sleepable) {
    check(slot, 0, !isUserAccessOpen())
    check(slot, 9, heldLocks().isEmpty)
    let code = code(trap)
    let frame = withUserFrame { $0.all }
    #if arch(x86_64)
    if code == .singleStep {
        state.value.programs[slot].steps.wrappingAdd(1, ordering: .relaxed)
        var new = frame
        new.rflags &= ~0x100
        withUserFrame { registers in
            do throws(Errno) { try registers.setRegisters(new) } catch { check(slot, 10, false) }
        }
        return
    }
    let resume = frame.r15
    #elseif arch(arm64)
    let resume = frame.x.28
    #elseif arch(riscv64)
    let resume = frame.s.11
    #endif
    let count = state.value.programs[slot].trace.load(ordering: .relaxed)
    state.value.programs[slot].trace.store(count << 4 | code.rawValue, ordering: .relaxed)
    if case .page(let fault) = trap {
        // What the traps program may not do is mapped, but for the kernel's address.
        let isForbidden = state.value.programs[slot].kind.load(ordering: .relaxed) == Kind.traps.rawValue
            && fault.wanted != .read
        check(slot, 11, refusal == (isForbidden ? .forbidden : .notMapped) && fault.isFromUser)
        if state.value.programs[slot].kind.load(ordering: .relaxed) == Kind.traps.rawValue {
            let wanted = switch fault.wanted {
            case .read: programKernelAddress()
            case .write: codePage
            case .execute: dataPage
            }
            check(slot, 12, fault.address == wanted)
        }
    } else {
        check(slot, 11, refusal == nil)
    }
    // Past what trapped. A kind that the program does not expect ends it.
    if count > 0xffff_ffff { return exitProgram(&context) }
    withUserFrame { $0.setProgramCounter(resume) }
}

/// `_exit`: the way back does the rest.
private func exitProgram(_ context: inout Sleepable) {
    _ = programs.value.withCurrent { $0.endProcess(.exited(0), &context) }
}

/// `ProgramFormat.released`: the thread is on its way out.
func userReleased(_ slot: Int) {
    state.value.programs[slot].done.store(1, ordering: .releasing)
}

/// `ProgramFormat.deliver`: a post has brought it to the way back.
func userDelivered(_ slot: Int) {
    check(slot, 9, heldLocks().isEmpty)
    state.value.programs[slot].boundaries.wrappingAdd(1, ordering: .releasing)
}

/// A word of the kernel's, which a program asks for.
private func programKernelAddress() -> UInt64 {
    // The kernel's mapping of the first program's data: there, but not for a program.
    state.value.programs[0].data.load(ordering: .relaxed)
}

// MARK: The threads

private enum UserRunner: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        let slot = Int(object.object.id - firstUser)
        let kind = Kind(rawValue: state.value.programs[slot].kind.load(ordering: .relaxed))!
        programs.value.give(object)
        _ = programs.value.withCurrent { $0.startRunning(&context) }
        do throws(Errno) {
            giveUserRegisters(try UserRegisters())
        } catch {
            check(slot, 13, false)
            _ = programs.value.withCurrent { $0.takeOffList(&context) }
            state.value.programs[slot].done.store(1, ordering: .releasing)
            // Sound: borrows nothing that could end before the mapping does.
            endCurrentThread(unsafe Sleepable())
        }
        // Sound: the space stays until this thread has been joined.
        unsafe setOwnProgramRoot(state.value.programs[slot].root.load(ordering: .relaxed),
                                 space: state.value.programs[slot].space.load(ordering: .relaxed))
        let start = switch kind {
        case .registers: entry(1)
        case .traps: entry(2)
        case .hostile: entry(3)
        case .fork: entry(6)
        default: entry(4)
        }
        withUserFrame { $0.start(at: start, stack: dataPage, argument: programKernelAddress()) }
        // Sound: the thread's own, and the line does not return.
        enterProgram(unsafe Sleepable())
    }
}

/// Fills a program's memory, with its code from the kernel's `code`.
private func prepare(
    _ slot: Int, _ kind: Kind, _ space: borrowing Space, code: UInt64, _ context: inout Sleepable
) throws(Errno) {
    try space.load(codePage, code, Int(programAddress(7) - programAddress(0)), &context)
    try space.map(dataPage, Protection.read.union(.write), &context)
    let dataFrame = try space.frame(dataPage, &context)
    state.value.programs[slot].data.store(dataFrame, ordering: .relaxed)
    state.value.programs[slot].kind.store(kind.rawValue, ordering: .relaxed)
    state.value.programs[slot].wrong.store(0, ordering: .relaxed)
    state.value.programs[slot].calls.store(0, ordering: .relaxed)
    state.value.programs[slot].trace.store(0, ordering: .relaxed)
    state.value.programs[slot].steps.store(0, ordering: .relaxed)
    state.value.programs[slot].boundaries.store(0, ordering: .relaxed)
    state.value.programs[slot].done.store(0, ordering: .relaxed)
    state.value.programs[slot].status.store(0, ordering: .relaxed)
    fill(slot)
    state.value.programs[slot].root.store(space.rootAddress, ordering: .relaxed)
    state.value.programs[slot].space.store(space.spaceAddress, ordering: .relaxed)
    #if arch(x86_64)
    // `syscall` as the last two bytes of the user half.
    try space.load(edgePage + 4094, code + (programAddress(5) - programAddress(0)), 2, &context)
    #endif
}

/// A program's thread, and its process, which has one thread.
private struct Started: ~Copyable {
    let handle: ThreadHandle
    let process: Ref<Process>
    let slot: Int

    var thread: ThreadRef { handle.thread }

    /// Waits for the thread's end, and collects its process: how it exited is noted.
    consuming func join(_ context: inout Sleepable) {
        let process = process.share()
        let slot = slot
        handle.join(&context)
        let status = endProcess(process, &context)
        state.value.programs[slot].status.store(
            status == .exited(0) ? 1 : status == .killed(.kill, hasCore: false) ? 2 : 3, ordering: .relaxed)
    }
}

@inline(never) private func start(
    _ slot: Int, on binding: Binding, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) -> Started {
    let number = firstUser + Int32(slot)
    let process = try processes.process(nil, &context)
    // What a post to it sends, to bring it to its way back.
    catchSignals(SignalSet(.user1), in: process, &context)
    let thread = try newProgramThread(number, of: process, &context)
    let handle = try spawn(UserRunner.self, thread, ThreadName("user", slot), priority: 120, on: binding, &context)
    return Started(handle: handle, process: process, slot: slot)
}

private func isRight(_ slot: Int, _ name: StaticString) -> Bool {
    let bits = state.value.programs[slot].wrong.load(ordering: .relaxed)
    let kind = Kind(rawValue: state.value.programs[slot].kind.load(ordering: .relaxed))!
    let trace = state.value.programs[slot].trace.load(ordering: .relaxed)
    var right = bits == 0 && trace == expectedTrace(kind) && state.value.programs[slot].done.load(ordering: .acquiring) == 1
    #if arch(x86_64)
    if kind == .hostile && state.value.programs[slot].steps.load(ordering: .relaxed) == 0 { right = false }
    #endif
    if !right {
        log("  \(name): program \(slot) wrong \(hex: bits), trace \(hex: trace), \(state.value.programs[slot].calls.load(ordering: .relaxed)) calls")
    }
    return right
}

/// CPU `preferred`, or the first where the boot has refused it.
private func cpu(_ preferred: Int) -> Int { isCpuUsable(preferred) ? preferred : 0 }

/// Runs beside programs on their CPU, above them, so that interrupts preempt them: in their
/// computing, and in the kernel's copies.
private enum Preempter: ThreadBody {
    struct Nothing: Counted, ~Copyable { let references = RefCount() }
    static func run(_ object: consuming Ref<Nothing>, _ context: inout Sleepable) {
        // In an emulator on a busy machine a wake-up may take longer than the time until the
        // next, and then the threads below would never run. So they get a few times what
        // the last one took.
        let shortest = platform.value.frequency / 20_000, longest = platform.value.frequency / 50
        var rest = shortest
        while stopPreempting.load(ordering: .relaxed) == 0 {
            let due = platform.value.now() &+ rest
            sleepThread(until: due, &context)
            rest = min(max(shortest, 4 &* (platform.value.now() &- due)), longest)
            if isUserAccessOpen() { foundOpen.wrappingAdd(1, ordering: .relaxed) }
            preempted.wrappingAdd(1, ordering: .relaxed)
        }
    }
}

private let stopPreempting = Atomic<UInt64>(0)
private let preempted = Atomic<UInt64>(0)
private let foundOpen = Atomic<UInt64>(0)

private func startPreempter(on cpu: Int, _ context: inout Sleepable) throws(Errno) -> ThreadHandle {
    stopPreempting.store(0, ordering: .relaxed)
    guard let nothing = Ref(Preempter.Nothing()) else { throw .ENOMEM }
    return try spawn(Preempter.self, nothing, "preempter", priority: 80, on: .cpu(cpu), &context)
}

// MARK: Programs that run

/// Two programs on one CPU and two anywhere, with a thread of the kernel's between them.
private func testRegisters(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable, code: UInt64
) throws(Errno) {
    let first = try Space(), second = try Space()
    let third = try Space(), fourth = try Space()
    try prepare(0, .registers, first, code: code, &context)
    try prepare(1, .registers, second, code: code, &context)
    try prepare(2, .registers, third, code: code, &context)
    try prepare(3, .registers, fourth, code: code, &context)
    let preempter = try startPreempter(on: cpu(1), &context)
    let a = try start(0, on: .cpu(cpu(1)), processes, &context)
    let b = try start(1, on: .cpu(cpu(1)), processes, &context)
    let c = try start(2, on: .any, processes, &context), d = try start(3, on: .any, processes, &context)
    // Posts until they end: each interrupts a program wherever it computes.
    let threads: InlineArray<4, ThreadRef> = [a.thread, b.thread, c.thread, d.thread]
    var isRunning = true
    while isRunning {
        isRunning = false
        for slot in 0..<4 where state.value.programs[slot].done.load(ordering: .acquiring) == 0 {
            post(.signal, to: threads[slot], &context)
            isRunning = true
        }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 5_000, &context)
    }
    a.join(&context)
    b.join(&context)
    c.join(&context)
    d.join(&context)
    stopPreempting.store(1, ordering: .relaxed)
    preempter.join(&context)
    var right = true
    for slot in 0..<4 {
        if !isRight(slot, "registers") { right = false }
        if state.value.programs[slot].calls.load(ordering: .relaxed) != 3 * rounds + 1 { right = false }
    }
    report("a program's registers come back", right)
    report("a program's memory is left with it", first.isUnused && second.isUnused && third.isUnused && fourth.isUnused)
    first.end(&context)
    second.end(&context)
    third.end(&context)
    fourth.end(&context)
}

private func testOne(
    _ kind: Kind, _ processes: borrowing TestProcesses, _ context: inout Sleepable, code: UInt64
) throws(Errno) -> Bool {
    let space = try Space()
    try prepare(0, kind, space, code: code, &context)
    try start(0, on: .any, processes, &context).join(&context)
    let right = isRight(0, "traps") && space.isUnused
    space.end(&context)
    return right
}

private let processLock = Late<SpinLock<UInt64>>()

private func post(_ bits: Attention, to thread: ThreadRef, _ context: inout Sleepable) {
    processLock.value.withLock(&context) { posts, spinning in
        posts &+= 1
        postAttention(bits, to: thread, &spinning)
    }
}

/// Whether `body` became true within a second.
private func waitFor(_ context: inout Sleepable, _ body: () -> Bool) -> Bool {
    let deadline = platform.value.now() &+ platform.value.frequency
    while !body() {
        if platform.value.now() > deadline { return false }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
    }
    return true
}

/// A program that only computes, alone on its CPU, so that no timer of the scheduler's comes:
/// only the interrupt of a post brings it to the kernel.
private func testPost(_ processes: borrowing TestProcesses, _ context: inout Sleepable, code: UInt64) throws(Errno) {
    let space = try Space()
    try prepare(0, .spin, space, code: code, &context)
    let handle = try start(0, on: .cpu(cpu(2)), processes, &context)
    let member = processReference(handle.process, &context)
    var right = true
    var longest: UInt64 = 0
    for round: UInt64 in 1...20 {
        // It computes again.
        let count = load(data(0, USER_DATA_COUNT))
        if !waitFor(&context, { load(data(0, USER_DATA_COUNT)) > count + 100 }) { right = false }
        let posted = platform.value.now()
        sendSignal(.user1, to: member, &context)
        if !waitFor(&context, { state.value.programs[0].boundaries.load(ordering: .acquiring) >= round }) {
            right = false
            break
        }
        longest = max(longest, platform.value.now() &- posted)
    }
    // Killed where it computes: the way back takes the signal, and exit follows.
    sendSignal(.kill, to: member, &context)
    if !waitFor(&context, { state.value.programs[0].done.load(ordering: .acquiring) == 1 }) {
        right = false
        // It ends by itself, so that the test can.
        store(data(0, USER_DATA_STOP), 1)
    }
    handle.join(&context)
    if !right { log("  post: longest \(longest * 1_000_000 / platform.value.frequency) us") }
    if state.value.programs[0].status.load(ordering: .relaxed) != 2 { right = false }
    report("a computing program notices a post", right && isRight(0, "post"))
    space.end(&context)
}

// MARK: Copies

private let copyWrong = Atomic<UInt64>(0)

private func expect(_ bit: UInt64, _ isRight: Bool) {
    if !isRight || isUserAccessOpen() { copyWrong.bitwiseOr(1 << bit, ordering: .relaxed) }
}

/// Whether `body` throws `errno`.
private func fails(_ errno: Errno, _ body: () throws(Errno) -> Void) -> Bool {
    do throws(Errno) {
        try body()
    } catch {
        return error == errno
    }
    return false
}

private func succeeds(_ body: () throws(Errno) -> Void) -> Bool {
    do throws(Errno) {
        try body()
    } catch {
        return false
    }
    return true
}

private func output(_ address: UInt64) -> UserOutput { UserOutput(truncatingIfNeeded: UInt(address)) }
private func input(_ address: UInt64) -> UserInput { UserInput(truncatingIfNeeded: UInt(address)) }
private func both(_ address: UInt64) -> UserInOut { UserInOut(truncatingIfNeeded: UInt(address)) }

private func range(_ address: UInt64, _ count: Int) throws(Errno) -> UserRange {
    try UserRange(UInt(address), count: count)
}

/// The kernel's bytes at `address`, as a span to copy into.
@_lifetime(immortal)
private func span(_ address: UInt64, _ count: Int) -> MutableRawSpan {
    // Sound: a part of a mapping of the test's, which outlives every span of it.
    let span = unsafe MutableRawSpan(_unsafeStart: UnsafeMutableRawPointer(bitPattern: UInt(address))!, byteCount: count)
    return unsafe _overrideLifetime(span, borrowing: ())
}

@_lifetime(immortal)
private func bytes(_ address: UInt64, _ count: Int) -> RawSpan {
    // Sound: the same, to copy out of.
    let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(address))!, byteCount: count)
    return unsafe _overrideLifetime(span, borrowing: ())
}

private func equal(_ a: UInt64, _ b: UInt64, _ count: Int) -> Bool {
    for offset in 0..<UInt64(count) where byte(a + offset) != byte(b + offset) { return false }
    return true
}

/// The cases of single copies. `kernel` and `other` are two buffers of the kernel's, and
/// `seen` is the kernel's address of the program's data page.
private func copies(
    _ memory: borrowing AddressSpace, _ kernel: UInt64, _ other: UInt64, _ seen: UInt64, _ context: inout Sleepable
) {
    for offset: UInt64 in 0..<256 { setByte(kernel + offset, UInt8(truncatingIfNeeded: offset &* 7 &+ 1)) }
    // Up to the end of the page, after which there is none.
    for (length, start) in [(100, 4096 - 100), (13, 4096 - 13), (1, 4095), (256, 3)] as InlineArray<4, (Int, UInt64)> {
        for offset: UInt64 in 0..<256 { setByte(other + offset, 0) }
        expect(0, succeeds { () throws(Errno) in
            try memory.copyOut(bytes(kernel, length), to: try range(dataPage + start, length), &context)
        } && equal(seen + start, kernel, length))
        expect(1, succeeds { () throws(Errno) in
            var into = span(other, length)
            try memory.copyIn(try range(dataPage + start, length), into: &into, &context)
        } && equal(other, kernel, length))
    }
    expect(2, fails(.EFAULT) { () throws(Errno) in
        try memory.copyOut(bytes(kernel, 101), to: try range(dataPage + 4096 - 100, 101), &context)
    })
    expect(3, fails(.EFAULT) { () throws(Errno) in
        var into = span(other, 8)
        try memory.copyIn(try range(missingPage, 8), into: &into, &context)
    })
    // Nothing to copy: nothing is touched.
    expect(4, succeeds { () throws(Errno) in
        var into = span(other, 8)
        try memory.copyIn(try range(missingPage, 0), into: &into, &context)
    })
    // The kernel's addresses are refused before anything is touched.
    expect(5, fails(.EFAULT) { () throws(Errno) in _ = try range(programKernelAddress(), 8) })
    expect(5, fails(.EFAULT) { () throws(Errno) in _ = try range(UInt64(UserRange.end) - 1, 2) })
    expect(5, fails(.EFAULT) { () throws(Errno) in
        var into = span(other, 8)
        _ = try memory.copyInString(input(programKernelAddress()), into: &into, &context)
    })
    expect(5, fails(.EFAULT) { () throws(Errno) in
        _ = try memory.fetch(UInt64.self, input(programKernelAddress()), &context)
    })
    // Strings.
    for offset: UInt64 in 0..<8 { setByte(seen + 4088 + offset, UInt8(0x61 + offset)) }
    setByte(seen + 4095, 0)
    expect(6, succeeds { () throws(Errno) in
        var into = span(other, 64)
        let length = try memory.copyInString(input(dataPage + 4091), into: &into, &context)
        expect(6, length == 4 && equal(other, seen + 4091, 5))
    })
    expect(7, fails(.ENAMETOOLONG) { () throws(Errno) in
        var into = span(other, 4)
        _ = try memory.copyInString(input(dataPage + 4091), into: &into, &context)
    })
    setByte(seen + 4095, 0x68)
    expect(8, fails(.EFAULT) { () throws(Errno) in
        var into = span(other, 64)
        _ = try memory.copyInString(input(dataPage + 4091), into: &into, &context)
    })
    // A structure.
    store(seen + 4080, 0x1122_3344_5566_7788)
    store(seen + 4088, 0x99aa_bbcc_ddee_ff00)
    expect(9, succeeds { () throws(Errno) in
        let pair = try memory.read((UInt64, UInt64).self, input(dataPage + 4080), &context)
        expect(9, pair.0 == 0x1122_3344_5566_7788 && pair.1 == 0x99aa_bbcc_ddee_ff00)
    })
    expect(10, fails(.EFAULT) { () throws(Errno) in
        _ = try memory.read((UInt64, UInt64).self, input(dataPage + 4088), &context)
    })
    words(memory, seen, &context)
}

/// Single words, for `umtx`.
private func words(_ memory: borrowing AddressSpace, _ seen: UInt64, _ context: inout Sleepable) {
    expect(11, succeeds { () throws(Errno) in
        try memory.store(0xdead_beef as UInt32, to: output(dataPage + 64), &context)
        try memory.store(0x0123_4567_89ab_cdef as UInt64, to: output(dataPage + 72), &context)
        expect(11, try memory.fetch(UInt32.self, input(dataPage + 64), &context) == 0xdead_beef)
        expect(11, try memory.fetch(UInt64.self, input(dataPage + 72), &context) == 0x0123_4567_89ab_cdef)
        expect(11, load(seen + 72) == 0x0123_4567_89ab_cdef && load(seen + 64) & 0xffff_ffff == 0xdead_beef)
    })
    expect(12, fails(.EFAULT) { () throws(Errno) in _ = try memory.fetch(UInt32.self, input(dataPage + 66), &context) })
    expect(12, fails(.EFAULT) { () throws(Errno) in
        try memory.store(1 as UInt64, to: output(dataPage + 76), &context)
    })
    expect(13, fails(.EFAULT) { () throws(Errno) in try memory.store(1 as UInt32, to: output(missingPage), &context) })
    expect(13, fails(.EFAULT) { () throws(Errno) in _ = try memory.fetch(UInt64.self, input(missingPage), &context) })
    expect(13, succeeds { () throws(Errno) in _ = try memory.fetch(UInt64.self, input(readOnlyPage), &context) })
    expect(14, fails(.EFAULT) { () throws(Errno) in try memory.store(1 as UInt32, to: output(readOnlyPage), &context) })
    expect(14, fails(.EFAULT) { () throws(Errno) in
        try memory.copyOut(bytes(seen, 8), to: try range(readOnlyPage, 8), &context)
    })
    // Where the CPU has lost its reservation it may say only that, and the caller tries again.
    expect(15, fails(.EFAULT) { () throws(Errno) in
        var found = try memory.compareExchange(both(readOnlyPage), expected: 0 as UInt32, desired: 1, &context)
        while !found.wasStored && found.old == 0 {
            found = try memory.compareExchange(both(readOnlyPage), expected: 0 as UInt32, desired: 1, &context)
        }
    })
    expect(15, fails(.EFAULT) { () throws(Errno) in
        _ = try memory.compareExchange(both(missingPage), expected: 0 as UInt64, desired: 1, &context)
    })
    // One that stores, after as many tries as the CPU takes, and one that does not.
    expect(16, succeeds { () throws(Errno) in
        // Its top bit set, which riscv64 extends as it loads a word.
        try memory.store(0x8000_0001 as UInt32, to: output(dataPage + 64), &context)
        var found = try memory.compareExchange(both(dataPage + 64), expected: 0x8000_0001 as UInt32, desired: 5, &context)
        while !found.wasStored && found.old == 0x8000_0001 {
            found = try memory.compareExchange(both(dataPage + 64), expected: 0x8000_0001 as UInt32, desired: 5, &context)
        }
        expect(16, found.wasStored && found.old == 0x8000_0001 && load(seen + 64) & 0xffff_ffff == 5)
        let other = try memory.compareExchange(both(dataPage + 64), expected: 6 as UInt32, desired: 7, &context)
        expect(16, !other.wasStored && other.old == 5 && load(seen + 64) & 0xffff_ffff == 5)
        try memory.store(8 as UInt64, to: output(dataPage + 72), &context)
        var wide = try memory.compareExchange(both(dataPage + 72), expected: 8 as UInt64, desired: 9, &context)
        while !wide.wasStored && wide.old == 8 {
            wide = try memory.compareExchange(both(dataPage + 72), expected: 8 as UInt64, desired: 9, &context)
        }
        expect(16, wide.wasStored && load(seen + 72) == 9)
    })
}

/// Copies of many pages, again and again, while a thread above this one takes the CPU: some
/// of its interrupts come inside a copy, and it runs before the copy goes on.
private func longCopies(_ memory: borrowing AddressSpace, _ kernel: UInt64, _ context: inout Sleepable) {
    let size = bufferPages * 4096
    let trapsBefore = userCopyTraps()
    let deadline = platform.value.now() &+ 10 * platform.value.frequency
    var turn: UInt64 = 0
    while userCopyTraps() < trapsBefore + 20 && platform.value.now() < deadline {
        turn &+= 1
        for offset in stride(from: 0, to: UInt64(size), by: 8) { store(kernel + offset, offset &+ turn) }
        // Most of the time is in the copies, so that most interrupts are.
        for _ in 0..<16 {
            expect(17, succeeds { () throws(Errno) in
                try memory.copyOut(bytes(kernel, size), to: try range(bufferStart, size), &context)
                var into = span(kernel + UInt64(size), size)
                try memory.copyIn(try range(bufferStart, size), into: &into, &context)
            })
        }
        expect(18, equal(kernel, kernel + UInt64(size), size))
    }
    expect(19, userCopyTraps() >= trapsBefore + 20)
}

/// What the entry of the program's page says now.
private func entry(of memory: borrowing AddressSpace, at address: UInt64, _ context: inout Sleepable) -> SpaceEntry {
    KernelWorld().entry(memory.tables, page: address >> 12, &context)
}

private enum Copier: ThreadBody {
    /// A thread of the kernel's in a program's memory, with no program's object.
    struct Nothing: Counted, ~Copyable { let references = RefCount() }
    static func run(_ object: consuming Ref<Nothing>, _ context: inout Sleepable) {
        let slot = 0
        let space = state.value.programs[slot].space.load(ordering: .relaxed)
        // Sound: the space stays until this thread has been joined.
        unsafe setOwnProgramRoot(state.value.programs[slot].root.load(ordering: .relaxed), space: space)
        // Sound: the same.
        let memory = unsafe UnsafePointer<AddressSpace>(bitPattern: UInt(space))!
        do throws(Errno) {
            let buffers = try Mapping.memory(pages: 2 * bufferPages, &context)
            let seen = state.value.programs[slot].data.load(ordering: .relaxed)
            // Sound: as above, here and below.
            unsafe copies(memory.pointee, buffers.start.rawValue, buffers.start.rawValue + 4096, seen, &context)
            // Across a page that is not there until the fault makes it.
            // Sound: as above.
            expect(21, unsafe entry(of: memory.pointee, at: lazyPage, &context) == .none)
            expect(20, succeeds { () throws(Errno) in
                // Sound: as above.
                try unsafe memory.pointee.copyOut(
                    bytes(buffers.start.rawValue, 64), to: try range(lazyPage + 100, 64), &context)
                var into = span(buffers.start.rawValue + 4096, 64)
                // Sound: as above.
                try unsafe memory.pointee.copyIn(try range(lazyPage + 100, 64), into: &into, &context)
            } && equal(buffers.start.rawValue, buffers.start.rawValue + 4096, 64))
            // Sound: as above.
            expect(21, unsafe entry(of: memory.pointee, at: lazyPage, &context) != .none)
            // Sound: as above.
            unsafe longCopies(memory.pointee, buffers.start.rawValue, &context)
            buffers.end(&context)
        } catch {
            expect(22, false)
        }
        // Sound: none from here on.
        unsafe setOwnProgramRoot(0, space: 0)
    }
}

private func testCopies(_ context: inout Sleepable) throws(Errno) {
    let space = try Space()
    try space.map(dataPage, Protection.read.union(.write), &context)
    try space.map(readOnlyPage, .read, &context)
    try space.map(lazyPage, Protection.read.union(.write), &context)
    try space.map(bufferStart, pages: UInt64(bufferPages), Protection.read.union(.write), &context)
    let seen = try space.frame(dataPage, &context)
    state.value.programs[0].data.store(seen, ordering: .relaxed)
    state.value.programs[0].root.store(space.rootAddress, ordering: .relaxed)
    state.value.programs[0].space.store(space.spaceAddress, ordering: .relaxed)

    let openBefore = userCopyTrapsLeftOpen()
    foundOpen.store(0, ordering: .relaxed)
    let preempter = try startPreempter(on: cpu(1), &context)
    guard let object = Ref(Copier.Nothing()) else { throw .ENOMEM }
    try spawn(Copier.self, object, "copier", priority: 120, on: .cpu(cpu(1)), &context).join(&context)
    stopPreempting.store(1, ordering: .relaxed)
    preempter.join(&context)
    let bits = copyWrong.load(ordering: .relaxed)
    if bits != 0 {
        log("  copies: wrong \(hex: bits), traps \(userCopyTraps())")
    }
    report("copies to and from a program", bits == 0 && space.isUnused)
    report("a trap inside a copy closes the way to the program's pages",
           userCopyTrapsLeftOpen() == openBefore && foundOpen.load(ordering: .relaxed) == 0)
    space.end(&context)
}

private func test(seed: UInt64, _ context: inout Sleepable) throws(Errno) {
    try state.start(State())
    try processLock.start(SpinLock(0))
    let codeFrame = try Mapping.memory(pages: 1, &context)
    let code = codeFrame.start.rawValue
    let length = programAddress(7) - programAddress(0)
    precondition(length <= 4096, "the programs of the test fill more than a page")
    for offset: UInt64 in 0..<length { setByte(code + offset, byte(programAddress(0) + offset)) }

    // Each on tables of its own. With random preemption, the boot's or our own, so that
    // programs are switched at their interrupts too.
    setPreemptSeed(seed != 0 ? seed : 0x7573_6572)
    let interruptsBefore = userInterrupts()
    let processes = try TestProcesses(mountNumber: 93, &context)
    try testRegisters(processes, &context, code: code)
    report("programs were interrupted", userInterrupts() >= interruptsBefore + 20)
    // Without it for the rest: it gives the CPU to any thread that is ready, and these
    // count on the one above to take it.
    setPreemptSeed(0)
    report("a program's traps come back as they are", try testOne(.traps, processes, &context, code: code))
    report("what a program sets cannot harm the kernel", try testOne(.hostile, processes, &context, code: code))
    try testPost(processes, &context, code: code)
    processes.end(&context)
    try testCopies(&context)
    codeFrame.end(&context)
}

@inline(never) func testUserEntry(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    let seed = loader.number(of: "debug.kane.preempt_seed") ?? 0
    do throws(Errno) {
        try test(seed: seed, &context)
    } catch {
        log("  error \(error.rawValue)")
        report("programs in user mode", false)
    }
    setPreemptSeed(seed)
}

// MARK: A program that forks

/// The calls of the program that forks, by its parent and by each child. Only one of them
/// runs at a time: the parent waits for each.
private func forkCall(_ thread: borrowing ProgramThread, _ slot: Int, _ context: inout Sleepable) -> CallEnding {
    check(slot, 0, !isUserAccessOpen())
    switch Int32(truncatingIfNeeded: withUserFrame { $0.callNumber }) {
    case USER_CALL_FORK: forkFor(thread, slot, .fork, &context)
    case USER_CALL_VFORK: forkFor(thread, slot, .vfork, &context)
    case USER_CALL_FORKED:
        let first = withUserFrame { $0.argument(0) }, second = withUserFrame { $0.argument(1) }
        check(slot, 1, withUserFrame { $0.argument(2) == 0x5eed && $0.argument(3) == 0x5eed })
        #if arch(x86_64)
        let childsSecond: UInt64 = 1
        #else
        let childsSecond: UInt64 = 0
        #endif
        if first == 0 {
            check(slot, 2, second == childsSecond)
        } else {
            check(slot, 3, second == 0)
            waitForForked(thread, Int32(truncatingIfNeeded: first), slot, &context)
        }
    case USER_CALL_UNCHANGED: check(slot, 4, withUserFrame { $0.argument(0) } == 0)
    case USER_CALL_SHARED:
        check(slot, 5, withUserFrame { $0.argument(0) } == 0x88)
        // The child of `vfork`, a zombie since before the parent went on.
        waitForForked(thread, -1, slot, &context)
    case USER_CALL_DONE: return .process(.exited(0))
    default: check(slot, 6, false)
    }
    state.value.programs[slot].calls.wrappingAdd(1, ordering: .relaxed)
    return .none
}

private func forkFor(
    _ thread: borrowing ProgramThread, _ slot: Int, _ options: ForkOptions, _ context: inout Sleepable
) {
    do throws(Failure) {
        let number = try forkProcess(thread, options, &context)
        withUserFrame { $0.setResult(UInt64(number), 0) }
    } catch {
        check(slot, 7, false)
    }
}

/// `wait4` for the child, or for any with -1, which has exited with 0.
private func waitForForked(
    _ thread: borrowing ProgramThread, _ number: Int32, _ slot: Int, _ context: inout Sleepable
) {
    var report = ChildReport()
    do throws(Failure) {
        let isFound = try waitForChild(of: thread.process, WaitSelection.ofWait4(number), .exited, &report, &context)
        check(slot, 10, isFound && report.status == 0 && (number < 0 || report.process == number))
    } catch {
        check(slot, 10, false)
    }
}

/// A program in user mode forks, and its child runs as it does, on a copy of its memory.
/// Then it calls `vfork`, whose child writes to the memory that both have. ForkTest.swift
/// calls it.
@inline(never) func testUserFork(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) -> Bool {
    let codeFrame = try Mapping.memory(pages: 1, &context)
    let code = codeFrame.start.rawValue
    for offset: UInt64 in 0..<programAddress(7) - programAddress(0) {
        setByte(code + offset, byte(programAddress(0) + offset))
    }
    let space = try Space()
    try prepare(0, .fork, space, code: code, &context)
    let process = try processes.process(nil, &context)
    // The process's memory is the program's: fork copies what the process has.
    var memory: Use<AddressSpace>? = space.use.share()
    process.object.state.withLock(&context) { state, _ in swap(&state.space, &memory) }
    memory?.end(&context)
    let thread = try newProgramThread(firstUser, of: process, &context)
    let handle = try spawn(UserRunner.self, thread, ThreadName("user", 0), priority: 120, &context)
    Started(handle: handle, process: process, slot: 0).join(&context)
    let right = isRight(0, "fork") && state.value.programs[0].status.load(ordering: .relaxed) == 1
        && state.value.programs[0].calls.load(ordering: .relaxed) >= 4
    space.end(&context)
    codeFrame.end(&context)
    return right
}
