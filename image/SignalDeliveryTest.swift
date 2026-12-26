// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import Maps
import Processes
import SignalFrame
import Signals
import Synchronization

// Signals' delivery to programs in user mode, and their `sigreturn`
// (docs/lld/process-lifecycle.md, Delivery). The program is arch/<isa>/signals.S: it only
// calls, and the kernel here sets its registers, posts signals and looks at what its
// handler finds. What the handler would write it has the kernel write.

/// The threads with numbers from here on, up to `ThreadsTest.swift`'s, are of this test.
var firstSignaled: Int32 { 4000 }

private var codePage: UInt64 { 0x40_0000 }
private var dataPage: UInt64 { UInt64(USER_DATA) }
/// The word of `sigfastblock`, in the data page.
private var blockWord: UInt64 { dataPage + 64 }
private var stackStart: UInt64 { 0x1000_0000 }
private var stackTop: UInt64 { stackStart + 0x1_0000 - 64 }
private var alternateStart: UInt64 { 0x2000_0000 }
private var alternateSize: UInt64 { 0x1_0000 }
/// Never mapped.
private var missing: UInt64 { 0x3000_0000 }

private enum Scenario: UInt64 {
    case registers = 1, nested, alternate, badStack, forged, faults, blockedFault, ignoredFault, fastBlock
}

private struct State: ~Copyable {
    let scenario = Atomic<UInt64>(0)
    /// Calls of `STEP`, and of all.
    let steps = Atomic<UInt64>(0)
    let calls = Atomic<UInt64>(0)
    let handled = Atomic<UInt64>(0)
    let depth = Atomic<UInt64>(0)
    /// The number of the first check that failed, and one. 0 while none has.
    let wrong = Atomic<UInt64>(0)
    /// What one call leaves for a later one.
    let kept = Atomic<UInt64>(0)
    let other = Atomic<UInt64>(0)
    let forgeries = Atomic<UInt64>(0)
    let done = Atomic<UInt64>(0)
    /// 1: exited with 0. Else the signal that killed it, shifted up, with 2.
    let root = Atomic<UInt64>(0)
    let space = Atomic<UInt64>(0)
}

private let state = Late<State>()

private func check(_ what: UInt64, _ isRight: Bool) {
    // Which check: the first that failed is kept.
    if !isRight { _ = state.value.wrong.compareExchange(expected: 0, desired: what + 1, ordering: .relaxed) }
}

private func address(_ which: Int32) -> UInt64 {
    // Sound: only the address.
    UInt64(UInt(bitPattern: unsafe user_signal_program(which)))
}

/// Where part `which` of the program is in its memory.
private func entry(_ which: Int32) -> UInt64 { codePage + address(which) - address(0) }

// MARK: The layouts of the three

#if arch(x86_64)
private typealias L = AMD64Layout
private var mcontextOffset: UInt64 { L.__ucontext.uc_mcontext }
private var mcCounter: UInt64 { L.__mcontext.mc_rip }
/// The register that a handler changes.
private var mcChanged: UInt64 { L.__mcontext.mc_rbx }
private var mcArgument: UInt64 { L.__mcontext.mc_rdi }
private var mcResult: UInt64 { L.__mcontext.mc_rax }
private var mcNumber: UInt64 { L.__mcontext.mc_rax }
/// %xmm7.
private var mcVector: UInt64 { L.__mcontext.mc_fpstate + 160 + 7 * 16 }
private var vectorWord: Int { 34 }
private var callLength: UInt64 { 2 }
private var illegalLength: UInt64 { 2 }
/// `sigcode` calls the handler, which pushes a word.
private var pushed: UInt64 { 8 }
private var pageFaultTrap: UInt64 { 12 }
#elseif arch(arm64)
private typealias L = ARM64Layout
private var mcontextOffset: UInt64 { L.__ucontext.uc_mcontext }
private var mcCounter: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_elr }
private var mcChanged: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_x + 19 * 8 }
private var mcArgument: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_x }
private var mcResult: UInt64 { mcArgument }
private var mcNumber: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_x + 8 * 8 }
/// q7.
private var mcVector: UInt64 { L.__mcontext.mc_fpregs + L.fpregs.fp_q + 7 * 16 }
private var vectorWord: Int { 14 }
private var callLength: UInt64 { 4 }
private var illegalLength: UInt64 { 4 }
private var pushed: UInt64 { 0 }
private var pageFaultTrap: UInt64 { 0x24 }
#elseif arch(riscv64)
private typealias L = RISCV64Layout
private var mcontextOffset: UInt64 { L.__ucontext.uc_mcontext }
private var mcCounter: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_sepc }
private var mcChanged: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_s + 5 * 8 }
private var mcArgument: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_a }
private var mcResult: UInt64 { mcArgument }
private var mcNumber: UInt64 { L.__mcontext.mc_gpregs + L.gpregs.gp_t }
/// f8.
private var mcVector: UInt64 { L.__mcontext.mc_fpregs + L.fpregs.fp_x + 8 * 16 }
private var vectorWord: Int { 8 }
private var callLength: UInt64 { 4 }
private var illegalLength: UInt64 { 4 }
private var pushed: UInt64 { 0 }
private var pageFaultTrap: UInt64 { 13 }
#endif

// MARK: Registers

/// The registers that the program's calls leave alone, but for the stack pointer and what
/// a handler returns by.
#if arch(x86_64)
private var registerCount: Int { 12 }
private func general(_ f: TrapFrame) -> InlineArray<12, UInt64> {
    [f.rdi, f.rsi, f.rdx, f.r8, f.r9, f.rbx, f.rbp, f.r10, f.r12, f.r13, f.r14, f.r15]
}
private func setGeneral(_ f: inout TrapFrame, _ v: InlineArray<12, UInt64>) {
    f.rdi = v[0]; f.rsi = v[1]; f.rdx = v[2]; f.r8 = v[3]; f.r9 = v[4]; f.rbx = v[5]; f.rbp = v[6]
    f.r10 = v[7]; f.r12 = v[8]; f.r13 = v[9]; f.r14 = v[10]; f.r15 = v[11]
}
private var changedIndex: Int { 5 }
/// CF and DF, which a handler starts without.
private func setFlags(_ f: inout TrapFrame) { f.rflags |= 0x401 }
private func flagsAreSet(_ f: TrapFrame) -> Bool { f.rflags & 0x401 == 0x401 }
#elseif arch(arm64)
private var registerCount: Int { 30 }
private func general(_ f: TrapFrame) -> InlineArray<30, UInt64> {
    let x = f.x
    return [x.0, x.1, x.2, x.3, x.4, x.5, x.6, x.7, f.lr, x.9, x.10, x.11, x.12, x.13, x.14, x.15, x.16, x.17,
            x.18, x.19, x.20, x.21, x.22, x.23, x.24, x.25, x.26, x.27, x.28, x.29]
}
private func setGeneral(_ f: inout TrapFrame, _ v: InlineArray<30, UInt64>) {
    f.x = (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], f.x.8, v[9], v[10], v[11], v[12], v[13], v[14], v[15],
           v[16], v[17], v[18], v[19], v[20], v[21], v[22], v[23], v[24], v[25], v[26], v[27], v[28], v[29])
    f.lr = v[8]
}
private var changedIndex: Int { 19 }
/// Z and C.
private func setFlags(_ f: inout TrapFrame) { f.spsr = f.spsr & ~0xf000_0000 | 0x6000_0000 }
private func flagsAreSet(_ f: TrapFrame) -> Bool { f.spsr & 0xf000_0000 == 0x6000_0000 }
#elseif arch(riscv64)
private var registerCount: Int { 29 }
private func general(_ f: TrapFrame) -> InlineArray<29, UInt64> {
    let t = f.t, s = f.s, a = f.a
    return [f.ra, f.gp, f.tp, t.1, t.2, t.3, t.4, t.5, t.6, s.0, s.1, s.2, s.3, s.4, s.5, s.6, s.7, s.8, s.9,
            s.10, s.11, a.0, a.1, a.2, a.3, a.4, a.5, a.6, a.7]
}
private func setGeneral(_ f: inout TrapFrame, _ v: InlineArray<29, UInt64>) {
    f.ra = v[0]; f.gp = v[1]; f.tp = v[2]
    f.t = (f.t.0, v[3], v[4], v[5], v[6], v[7], v[8])
    f.s = (v[9], v[10], v[11], v[12], v[13], v[14], v[15], v[16], v[17], v[18], v[19], v[20])
    f.a = (v[21], v[22], v[23], v[24], v[25], v[26], v[27], v[28])
}
private var changedIndex: Int { 14 }
private func setFlags(_ f: inout TrapFrame) {}
private func flagsAreSet(_ f: TrapFrame) -> Bool { true }
#endif

private func pattern(_ seed: UInt64, _ index: Int) -> UInt64 { seed << 56 | UInt64(index + 1) * 0x0001_0203 }

/// Every register gets a value of `seed`'s, and the stack pointer `stack`.
@inline(never) private func fillRegisters(_ seed: UInt64, stack: UInt64) {
    var new = withUserFrame { $0.all }
    var values = general(new)
    for index in values.indices { values[index] = pattern(seed, index) }
    setGeneral(&new, values)
    setFlags(&new)
    #if arch(x86_64)
    new.rsp = stack
    // As `syscall`'s entry leaves it: the fourth argument is here too, and a call that is
    // made again takes it from here.
    new.rcx = new.r10
    #else
    new.sp = stack
    #endif
    withUserFrame { frame in
        do throws(Errno) { try frame.setRegisters(new) } catch { check(1, false) }
    }
}

/// Whether the frame has them. `changed` is what a handler put in one of them.
@inline(never) private func registersHold(_ seed: UInt64, changed: UInt64? = nil) -> Bool {
    let frame = withUserFrame { $0.all }
    let values = general(frame)
    var right = flagsAreSet(frame) && withUserFrame { $0.stackPointer } == stackTop
    for index in values.indices {
        let wanted = index == changedIndex ? changed ?? pattern(seed, index) : pattern(seed, index)
        if values[index] != wanted {
            log("    register \(index): \(hex: values[index]), not \(hex: wanted)")
            right = false
        }
    }
    return right
}

/// What a handler leaves: other values, but where it returns by.
@inline(never) private func trashRegisters() {
    var new = withUserFrame { $0.all }
    var values = general(new)
    for index in values.indices { values[index] = pattern(0x99, index) }
    #if arch(arm64)
    values[8] = new.lr
    #elseif arch(riscv64)
    // And `tp`, which `sigreturn` leaves as it is, as on stock.
    values[0] = new.ra
    values[2] = new.tp
    #endif
    setGeneral(&new, values)
    withUserFrame { frame in
        do throws(Errno) { try frame.setRegisters(new) } catch { check(1, false) }
    }
}

@inline(never) private func setVector(_ value: UInt64) {
    do throws(Errno) {
        var registers = try UserRegisters()
        copyOwnUserRegisters(into: &registers)
        var area = registers.mutableFloatingState
        area[vectorWord] = value
        #if arch(x86_64)
        // XSAVE's header: SSE is in use.
        if UserRegisters.stateComponents != 0 { area[64] |= 3 }
        #endif
        setOwnUserRegisters(from: registers)
    } catch {
        check(2, false)
    }
}

private func vector() -> UInt64 {
    withOwnRegisterState { $0.floatingState[vectorWord] }
}

// MARK: The program's memory

@inline(never) private func peek(
    _ caller: inout Caller, _ address: UInt64, _ count: Int = 8, _ context: inout Sleepable
) -> UInt64 {
    var word = InlineArray<1, UInt64>(repeating: 0)
    var span = word.mutableSpan
    var all = span.mutableBytes
    var bytes = all._mutatingExtracting(0..<count)
    do throws(Errno) {
        try caller.space.object.copyIn(try UserRange(UInt(address), count: count), into: &bytes, &context)
    } catch {
        check(3, false)
    }
    return word[0]
}

@inline(never) private func poke(
    _ caller: inout Caller, _ address: UInt64, _ value: UInt64, _ count: Int = 8, _ context: inout Sleepable
) {
    let word = InlineArray<1, UInt64>(repeating: value)
    do throws(Errno) {
        try caller.space.object.copyOut(
            word.span.bytes.extracting(0..<count), to: try UserRange(UInt(address), count: count), &context)
    } catch {
        check(3, false)
    }
}

// MARK: What the tests do to their process

private func catchSignal(
    _ thread: borrowing ProgramThread, _ signal: Signal, _ flags: SignalFlags, mask: SignalSet = .none,
    handler: UInt64? = nil, _ context: inout Sleepable
) {
    let action = SignalAction(handler: handler ?? entry(1), flags: flags, mask: mask)
    thread.process.object.state.withLock(&context) { state, _ in
        do throws(Errno) {
            state.throwAwayEverywhere(try state.signals.actions.set(action, for: signal, isFirstProcess: false))
        } catch {
            check(4, false)
        }
    }
}

private func action(
    _ thread: borrowing ProgramThread, _ signal: Signal, _ context: inout Sleepable
) -> SignalAction {
    thread.process.object.state.withLock(&context) { state, _ in state.signals.actions[signal] }
}

private func signals<R>(
    _ thread: borrowing ProgramThread, _ context: inout Sleepable, _ body: (inout ThreadSignals) -> R
) -> R {
    thread.process.object.state.withLock(&context) { state, _ in
        thread.share.withValue(&state) { body(&$0.signals) }
    }
}

private func mask(_ thread: borrowing ProgramThread, _ context: inout Sleepable) -> SignalSet {
    signals(thread, &context) { $0.mask }
}

private func raise(_ thread: borrowing ProgramThread, _ signal: Signal, _ context: inout Sleepable) {
    let member = processReference(thread.process, &context)
    sendSignal(signal, to: member, thread: thread.id, &context)
}

// MARK: The calls

/// What a handler finds as it starts, whatever the scenario. Gives the context's address.
@inline(never) private func checkEntry(_ caller: inout Caller, _ context: inout Sleepable) -> UInt64 {
    let (signal, info, ucontext, sp, frame) = withUserFrame {
        ($0.argument(0), $0.argument(1), $0.argument(2), $0.stackPointer, $0.all)
    }
    let start = sp &+ pushed
    check(10, start % 16 == 0 && ucontext == start + L.sigframe.sf_uc && info == start + L.sigframe.sf_si)
    check(11, peek(&caller, info + L.__siginfo.si_signo, 4, &context) == signal)
    #if arch(x86_64)
    check(12, frame.rflags & 0x500 == 0)
    #endif
    return ucontext
}

private func counter(_ caller: inout Caller, _ ucontext: UInt64, _ offset: UInt64, _ context: inout Sleepable) -> UInt64 {
    peek(&caller, ucontext + mcontextOffset + offset, 8, &context)
}

private func change(
    _ caller: inout Caller, _ ucontext: UInt64, _ offset: UInt64, _ value: UInt64, _ context: inout Sleepable
) {
    poke(&caller, ucontext + mcontextOffset + offset, value, 8, &context)
}

/// `rt_sigreturn` as the dispatcher would make it, with its error set.
private func sigreturn(
    _ thread: borrowing ProgramThread, _ caller: inout Caller, at address: UInt64, _ context: inout Sleepable
) -> Errno? {
    do throws(Errno) {
        try signalReturn(thread, &caller, at: address, &context)
        return nil
    } catch {
        withUserFrame { $0.setError(UInt64(error.rawValue)) }
        return error
    }
}

/// `ProgramFormat.systemCall`, for this test's threads.
func signaledSystemCall(
    _ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable
) -> CallEnding {
    let calls = state.value.calls.wrappingAdd(1, ordering: .relaxed).newValue
    // A program that goes round for ever ends the test, not the boot.
    if calls > 200 {
        check(0, false)
        return .process(.exited(1))
    }
    let scenario = Scenario(rawValue: state.value.scenario.load(ordering: .relaxed))!
    switch Int32(truncatingIfNeeded: withUserFrame { $0.callNumber }) {
    case USER_CALL_SIGNAL_START:
        thread.process.object.state.withLock(&context) { state, _ in state.image.signalCode = entry(2) }
        return .none
    case USER_CALL_SIGNAL_STEP:
        let number = state.value.steps.wrappingAdd(1, ordering: .relaxed).oldValue
        return step(scenario, number, thread, &caller, &context)
    case USER_CALL_SIGNAL_HANDLER:
        state.value.handled.wrappingAdd(1, ordering: .relaxed)
        state.value.depth.wrappingAdd(1, ordering: .relaxed)
        let ucontext = checkEntry(&caller, &context)
        handle(scenario, ucontext, thread, &caller, &context)
        return .none
    case USER_CALL_SIGNAL_RETURN:
        let at = withUserFrame { $0.argument(0) }
        if scenario == .forged && forge(thread, &caller, at, &context) { return .none }
        state.value.depth.wrappingSubtract(1, ordering: .relaxed)
        check(13, sigreturn(thread, &caller, at: at, &context) == nil)
        return .none
    default:
        check(5, false)
        return .process(.exited(1))
    }
}

private func step(
    _ scenario: Scenario, _ number: UInt64, _ thread: borrowing ProgramThread, _ caller: inout Caller,
    _ context: inout Sleepable
) -> CallEnding {
    switch scenario {
    case .registers: registersStep(number, thread, &context)
    case .nested: nestedStep(number, thread, &context)
    case .alternate: alternateStep(number, thread, &context)
    case .badStack: badStackStep(number, thread, &context)
    case .forged: forgedStep(number, thread, &context)
    case .faults, .blockedFault, .ignoredFault: faultStep(scenario, number, thread, &caller, &context)
    case .fastBlock: fastStep(number, thread, &caller, &context)
    }
}

private func handle(
    _ scenario: Scenario, _ ucontext: UInt64, _ thread: borrowing ProgramThread, _ caller: inout Caller,
    _ context: inout Sleepable
) {
    switch scenario {
    case .registers: registersHandler(ucontext, &caller, &context)
    case .nested: nestedHandler(ucontext, thread, &caller, &context)
    case .alternate: alternateHandler(ucontext, thread, &caller, &context)
    case .forged: forgedHandler(ucontext, &caller, &context)
    case .faults: faultHandler(ucontext, &caller, &context)
    case .fastBlock: fastHandler(&caller, &context)
    case .badStack, .blockedFault, .ignoredFault: check(14, false)
    }
}

private var done: CallEnding { .process(.exited(0)) }

// MARK: Every register, a vector register, restart and EINTR

@inline(never) private func registersStep(
    _ number: UInt64, _ thread: borrowing ProgramThread, _ context: inout Sleepable
) -> CallEnding {
    switch number {
    case 0:
        catchSignal(thread, .user1, .information | .restart, &context)
    case 1:
        check(20, registersHold(1) && vector() == 0x1111)
    case 2:
        // What the handler wrote into its context is what the program has now.
        check(21, registersHold(2, changed: 0x1234) && vector() == 0x2222)
    case 3:
        // The same call again, with all as it was.
        check(22, registersHold(3))
        withUserFrame { $0.setError(UInt64(Errno.EINTR.rawValue)) }
        raise(thread, .user1, &context)
        return .none
    default:
        return done
    }
    fillRegisters(number + 1, stack: stackTop)
    setVector(0x1111)
    raise(thread, .user1, &context)
    if number == 2 {
        state.value.kept.store(withUserFrame { $0.programCounter } - callLength, ordering: .relaxed)
        withUserFrame { $0.restartSystemCall() }
    }
    return .none
}

@inline(never) private func registersHandler(
    _ ucontext: UInt64, _ caller: inout Caller, _ context: inout Sleepable
) {
    let round = state.value.handled.load(ordering: .relaxed)
    if round < 4 {
        check(23, counter(&caller, ucontext, mcChanged, &context) == pattern(round, changedIndex))
        check(24, counter(&caller, ucontext, mcVector, &context) == 0x1111)
    }
    switch round {
    case 2:
        change(&caller, ucontext, mcChanged, 0x1234, &context)
        change(&caller, ucontext, mcVector, 0x2222, &context)
    case 3:
        check(25, counter(&caller, ucontext, mcCounter, &context) == state.value.kept.load(ordering: .relaxed))
        check(26, counter(&caller, ucontext, mcNumber, &context) == UInt64(USER_CALL_SIGNAL_STEP))
    case 4:
        check(27, counter(&caller, ucontext, mcResult, &context) == UInt64(Errno.EINTR.rawValue))
    default:
        break
    }
    trashRegisters()
    setVector(0x9999)
}

// MARK: Nested signals, SA_NODEFER, SA_RESETHAND, and the mask from before a wait

@inline(never) private func nestedStep(
    _ number: UInt64, _ thread: borrowing ProgramThread, _ context: inout Sleepable
) -> CallEnding {
    switch number {
    case 0:
        catchSignal(thread, .user1, .information, mask: SignalSet(.hangup), &context)
        catchSignal(thread, .user2, .information, &context)
        raise(thread, .user1, &context)
    case 1:
        // Each `SIGUSR1` once, the second when the first had returned.
        check(30, state.value.handled.load(ordering: .relaxed) == 3 && mask(thread, &context).isEmpty)
        catchSignal(thread, .user1, .information | .noDefer | .resetHandler, &context)
        raise(thread, .user1, &context)
    case 2:
        check(31, state.value.handled.load(ordering: .relaxed) == 4 && mask(thread, &context).isEmpty)
        // As `sigsuspend` leaves it: what the handler returns to is the mask from before,
        // and the frame would make the call again, but for the handler.
        signals(thread, &context) {
            $0.maskBefore = SignalSet(.hangup)
            $0.callEndsByHandler = true
        }
        raise(thread, .user2, &context)
        state.value.other.store(withUserFrame { $0.programCounter }, ordering: .relaxed)
        withUserFrame { $0.restartSystemCall() }
    default:
        check(32, mask(thread, &context) == SignalSet(.hangup) && state.value.handled.load(ordering: .relaxed) == 5)
        return done
    }
    return .none
}

@inline(never) private func nestedHandler(
    _ ucontext: UInt64, _ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable
) {
    let handled = state.value.handled.load(ordering: .relaxed)
    let depth = state.value.depth.load(ordering: .relaxed)
    let signal = withUserFrame { $0.argument(0) }
    let saved = peek(&caller, ucontext, 8, &context)
    let now = mask(thread, &context)
    let sp = withUserFrame { $0.stackPointer }
    switch handled {
    case 1:
        check(33, signal == 30 && depth == 1 && saved == 0 && now == SignalSet(.user1) | SignalSet(.hangup))
        state.value.kept.store(sp, ordering: .relaxed)
        raise(thread, .user2, &context)
        raise(thread, .user1, &context)
    case 2:
        // Not blocked, so it comes within the first. `SIGUSR1` is held.
        check(34, signal == 31 && depth == 2 && sp < state.value.kept.load(ordering: .relaxed))
        check(35, saved == (SignalSet(.user1) | SignalSet(.hangup)).low)
    case 3:
        check(36, signal == 30 && depth == 1)
    case 4:
        check(37, now.isEmpty && action(thread, .user1, &context).isDefault)
    default:
        check(38, signal == 31 && saved == SignalSet(.hangup).low && now == SignalSet(.user2))
        // The call has failed, and is not made again.
        check(39, counter(&caller, ucontext, mcCounter, &context) == state.value.other.load(ordering: .relaxed))
        check(39, counter(&caller, ucontext, mcResult, &context) == UInt64(Errno.EINTR.rawValue))
    }
}

// MARK: The alternate stack

private func isOnAlternate(_ address: UInt64) -> Bool {
    address >= alternateStart && address < alternateStart + alternateSize
}

/// `sigaltstack` where the program is now. Nil is success.
private func setAlternate(
    _ thread: borrowing ProgramThread, _ new: (UInt64, UInt64, Int32), _ context: inout Sleepable
) -> Errno? {
    let sp = withUserFrame { $0.stackPointer }
    do throws(Errno) {
        _ = try thread.alternateStack(change: new, at: sp, minimum: minimumSignalStack, &context)
        return nil
    } catch {
        return error
    }
}

@inline(never) private func alternateStep(
    _ number: UInt64, _ thread: borrowing ProgramThread, _ context: inout Sleepable
) -> CallEnding {
    switch number {
    case 0:
        fillRegisters(1, stack: stackTop)
        check(40, setAlternate(thread, (alternateStart, minimumSignalStack - 1, 0), &context) == .ENOMEM)
        check(40, setAlternate(thread, (alternateStart, alternateSize, 0), &context) == nil)
        catchSignal(thread, .user1, .information | .onStack | .noDefer, &context)
    case 1:
        check(41, registersHold(1) && state.value.handled.load(ordering: .relaxed) == 2)
        check(42, setAlternate(thread, (0, 0, AlternateStack.disabled), &context) == nil)
    default:
        check(43, state.value.handled.load(ordering: .relaxed) == 3)
        return done
    }
    raise(thread, .user1, &context)
    return .none
}

@inline(never) private func alternateHandler(
    _ ucontext: UInt64, _ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable
) {
    let handled = state.value.handled.load(ordering: .relaxed)
    let sp = withUserFrame { $0.stackPointer }
    let stack = ucontext + L.__ucontext.uc_stack
    let flags = peek(&caller, stack + L.sigaltstack.ss_flags, 4, &context)
    check(44, peek(&caller, stack + L.sigaltstack.ss_sp, 8, &context) == alternateStart)
    check(44, peek(&caller, stack + L.sigaltstack.ss_size, 8, &context) == alternateSize)
    switch handled {
    case 1:
        check(45, isOnAlternate(sp) && flags == 0)
        check(46, setAlternate(thread, (alternateStart, alternateSize, 0), &context) == .EPERM)
        state.value.kept.store(sp, ordering: .relaxed)
        raise(thread, .user1, &context)
    case 2:
        check(47, isOnAlternate(sp) && flags == UInt64(AlternateStack.onStack)
              && sp < state.value.kept.load(ordering: .relaxed))
    default:
        check(48, !isOnAlternate(sp) && flags == UInt64(AlternateStack.disabled))
    }
}

// MARK: A frame with nowhere to go

@inline(never) private func badStackStep(
    _ number: UInt64, _ thread: borrowing ProgramThread, _ context: inout Sleepable
) -> CallEnding {
    if number != 0 {
        check(50, false)
        return done
    }
    catchSignal(thread, .user1, .information, &context)
    // Ignored, and it kills all the same.
    catchSignal(thread, .illegalInstruction, .restart, handler: 1, &context)
    fillRegisters(1, stack: 4096)
    raise(thread, .user1, &context)
    return .none
}

// MARK: Forged frames

private struct Forgery {
    /// Where in the context, and what is put there, or set with what is there.
    var offset: UInt64
    var bits: UInt64
    var isSet = false
    var count = 8
    var errno = Errno.EINVAL
}

private func forgery(_ number: UInt64) -> Forgery? {
    #if arch(x86_64)
    let at = L.__ucontext.uc_mcontext
    return switch number {
    case 0: Forgery(offset: at + L.__mcontext.mc_flags, bits: 0x100, isSet: true, count: 4)
    case 1: Forgery(offset: at + L.__mcontext.mc_rflags, bits: 0x3000, isSet: true)
    case 2: Forgery(offset: at + L.__mcontext.mc_fsbase, bits: 0xffff_8000_0000_0000)
    case 3: Forgery(offset: at + L.__mcontext.mc_xfpustate, bits: missing, errno: .EFAULT)
    // A selector of the kernel's: `SIGBUS` is earned too.
    case 4: Forgery(offset: at + L.__mcontext.mc_cs, bits: 0x20)
    default: nil
    }
    #elseif arch(arm64)
    let at = L.__ucontext.uc_mcontext + L.__mcontext.mc_gpregs + L.gpregs.gp_spsr
    return switch number {
    case 0: Forgery(offset: at, bits: 5, isSet: true)
    case 1: Forgery(offset: at, bits: 0x80, isSet: true)
    default: nil
    }
    #elseif arch(riscv64)
    let at = L.__ucontext.uc_mcontext + L.__mcontext.mc_gpregs + L.gpregs.gp_sstatus
    return switch number {
    case 0: Forgery(offset: at, bits: 1 << 8, isSet: true)
    case 1: Forgery(offset: at, bits: 1 << 18, isSet: true)
    default: nil
    }
    #endif
}

private var forgeryCount: UInt64 {
    var count: UInt64 = 0
    while forgery(count) != nil { count += 1 }
    return count
}

/// Makes the next forgery of the first context, and `sigreturn` of it, which is refused.
/// False when there is none left: the call is then made as it is.
@inline(never) private func forge(
    _ thread: borrowing ProgramThread, _ caller: inout Caller, _ at: UInt64, _ context: inout Sleepable
) -> Bool {
    if at != state.value.other.load(ordering: .relaxed) { return false }
    let number = state.value.forgeries.wrappingAdd(1, ordering: .relaxed).oldValue
    guard let forgery = forgery(number) else {
        if number != forgeryCount { return false }
        // One that cannot be read at all.
        check(51, sigreturn(thread, &caller, at: missing, &context) == .EFAULT)
        return true
    }
    let was = peek(&caller, at + forgery.offset, forgery.count, &context)
    poke(&caller, at + forgery.offset, forgery.isSet ? was | forgery.bits : forgery.bits, forgery.count, &context)
    let refused = sigreturn(thread, &caller, at: at, &context)
    check(52, refused == forgery.errno)
    poke(&caller, at + forgery.offset, was, forgery.count, &context)
    return true
}

@inline(never) private func forgedStep(
    _ number: UInt64, _ thread: borrowing ProgramThread, _ context: inout Sleepable
) -> CallEnding {
    if number != 0 {
        // Nothing of what was forged is there.
        check(53, registersHold(1))
        check(54, state.value.forgeries.load(ordering: .relaxed) > forgeryCount)
        #if arch(x86_64)
        check(55, state.value.handled.load(ordering: .relaxed) == 2)
        #else
        check(55, state.value.handled.load(ordering: .relaxed) == 1)
        #endif
        return done
    }
    catchSignal(thread, .user1, .information, &context)
    catchSignal(thread, .bus, .information, &context)
    fillRegisters(1, stack: stackTop)
    raise(thread, .user1, &context)
    return .none
}

@inline(never) private func forgedHandler(_ ucontext: UInt64, _ caller: inout Caller, _ context: inout Sleepable) {
    let (signal, info) = withUserFrame { ($0.argument(0), $0.argument(1)) }
    if signal == 30 {
        state.value.other.store(ucontext, ordering: .relaxed)
    } else {
        // `BUS_OBJERR`.
        check(56, signal == 10 && peek(&caller, info + L.__siginfo.si_code, 4, &context) == 3)
    }
}

// MARK: Faults

@inline(never) private func faultStep(
    _ scenario: Scenario, _ number: UInt64, _ thread: borrowing ProgramThread, _ caller: inout Caller,
    _ context: inout Sleepable
) -> CallEnding {
    func fault(at address: UInt64) {
        withUserFrame { frame in
            frame.setProgramCounter(entry(3))
            frame.setArgument(0, address)
        }
    }
    switch (scenario, number) {
    case (.faults, 0):
        catchSignal(thread, .segmentation, .information, &context)
        catchSignal(thread, .illegalInstruction, .information, &context)
        poke(&caller, dataPage, 0x5555, 8, &context)
        fault(at: missing)
    case (.faults, 1):
        // The handler gave the load another address, and it was made again.
        #if arch(x86_64)
        check(60, withUserFrame { $0.all.rsi } == 0x5555)
        #elseif arch(arm64)
        check(60, withUserFrame { $0.all.x.1 } == 0x5555)
        #elseif arch(riscv64)
        check(60, withUserFrame { $0.all.a.1 } == 0x5555)
        #endif
        withUserFrame { $0.setProgramCounter(entry(4)) }
    case (.blockedFault, 0):
        catchSignal(thread, .segmentation, .information, &context)
        signals(thread, &context) { $0.mask = SignalSet(.segmentation) }
        fault(at: missing)
    case (.ignoredFault, 0):
        catchSignal(thread, .segmentation, .restart, handler: 1, &context)
        fault(at: missing)
    default:
        check(61, scenario == .faults && state.value.handled.load(ordering: .relaxed) == 2)
        return done
    }
    return .none
}

@inline(never) private func faultHandler(_ ucontext: UInt64, _ caller: inout Caller, _ context: inout Sleepable) {
    let (signal, info) = withUserFrame { ($0.argument(0), $0.argument(1)) }
    let code = peek(&caller, info + L.__siginfo.si_code, 4, &context)
    let address = peek(&caller, info + L.__siginfo.si_addr, 8, &context)
    let trap = peek(&caller, info + L.__siginfo._reason, 4, &context)
    if signal == 11 {
        // `SEGV_MAPERR`.
        check(62, code == 1 && address == missing && trap == pageFaultTrap)
        check(63, counter(&caller, ucontext, mcCounter, &context) == entry(3))
        change(&caller, ucontext, mcArgument, dataPage, &context)
    } else {
        check(64, signal == 4)
        check(65, counter(&caller, ucontext, mcCounter, &context) == entry(4))
        change(&caller, ucontext, mcCounter, entry(4) + illegalLength, &context)
    }
}

// MARK: sigfastblock

@inline(never) private func fastStep(
    _ number: UInt64, _ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable
) -> CallEnding {
    let handled = state.value.handled.load(ordering: .relaxed)
    func set(_ word: UInt64) -> Errno? {
        do throws(Errno) {
            try thread.setFastBlock(word, &context)
            return nil
        } catch {
            return error
        }
    }
    switch number {
    case 0:
        catchSignal(thread, .user1, .information, &context)
        catchSignal(thread, .segmentation, .information, &context)
        check(70, set(blockWord + 1) == .EINVAL)
        check(70, set(blockWord) == nil && set(blockWord) == .EBUSY)
        poke(&caller, blockWord, 0x10, 4, &context)
        raise(thread, .user1, &context)
    case 1:
        // Held back, and the word says so.
        check(71, handled == 0 && peek(&caller, blockWord, 4, &context) == 0x11)
        poke(&caller, blockWord, 1, 4, &context)
        do throws(Errno) {
            try thread.unblockFastBlock(&caller, &context)
        } catch {
            check(72, false)
        }
    case 2:
        check(73, handled == 1 && peek(&caller, blockWord, 4, &context) == 0)
        do throws(Errno) {
            try thread.unsetFastBlock(&caller, &context)
        } catch {
            check(74, false)
        }
        // A word that is not there.
        check(75, set(missing) == nil)
        raise(thread, .user1, &context)
    default:
        // `SIGSEGV` for the word, and the signal all the same. The word is forgotten.
        check(76, handled == 3 && set(blockWord) == nil)
        return done
    }
    return .none
}

@inline(never) private func fastHandler(_ caller: inout Caller, _ context: inout Sleepable) {
    let (signal, info) = withUserFrame { ($0.argument(0), $0.argument(1)) }
    if signal == 11 {
        check(77, peek(&caller, info + L.__siginfo.si_addr, 8, &context) == missing)
    } else {
        check(78, signal == 30)
    }
}

// MARK: The other functions of the format

func signaledReleased() {
    state.value.done.store(1, ordering: .releasing)
}

// MARK: The test

private enum Runner: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        programs.value.give(object)
        _ = programs.value.withCurrent { $0.startRunning(&context) }
        do throws(Errno) {
            giveUserRegisters(try UserRegisters())
        } catch {
            panic("a test's program has no memory for its registers")
        }
        // Sound: the space is the process's, which stays until this thread has been joined.
        unsafe setOwnProgramRoot(state.value.root.load(ordering: .relaxed),
                                 space: state.value.space.load(ordering: .relaxed))
        withUserFrame { $0.start(at: entry(0), stack: stackTop) }
        enterProgram(unsafe Sleepable())
    }
}

/// The program's memory, in its process's space.
@inline(never) private func load(_ process: borrowing Ref<Process>, _ context: inout Sleepable) throws(Errno) {
    let taken = process.object.state.withLock(&context) { state, _ in state.space?.share() }
    guard let space = taken else { throw .ENOMEM }
    do throws(Errno) {
        let write = Protection.read.union(.write)
        _ = try space.object.map(MapRequest(.fixed(codePage >> 12), pages: 1, write), &context)
        _ = try space.object.map(MapRequest(.fixed(dataPage >> 12), pages: 1, write), &context)
        _ = try space.object.map(MapRequest(.fixed(stackStart >> 12), pages: 16, write), &context)
        _ = try space.object.map(MapRequest(.fixed(alternateStart >> 12), pages: 16, write), &context)
        // Sound: the program's bytes, in the kernel's image.
        let code = unsafe RawSpan(_unsafeStart: user_signal_program(0), byteCount: Int(address(5) - address(0)))
        try space.object.write(code, at: codePage, &context)
        try space.object.protect(
            PageSpan(first: codePage >> 12, count: 1), Protection.read.union(.execute), &context)
    } catch {
        space.end(&context)
        throw error
    }
    state.value.root.store(space.object.userRoot, ordering: .relaxed)
    state.value.space.store(UInt64(space.objectAddress), ordering: .relaxed)
    space.end(&context)
}

@inline(never) private func run(
    _ scenario: Scenario, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) -> Bool {
    state.value.scenario.store(scenario.rawValue, ordering: .relaxed)
    state.value.steps.store(0, ordering: .relaxed)
    state.value.calls.store(0, ordering: .relaxed)
    state.value.handled.store(0, ordering: .relaxed)
    state.value.depth.store(0, ordering: .relaxed)
    state.value.wrong.store(0, ordering: .relaxed)
    state.value.kept.store(0, ordering: .relaxed)
    state.value.other.store(0, ordering: .relaxed)
    state.value.forgeries.store(0, ordering: .relaxed)
    state.value.done.store(0, ordering: .relaxed)
    let number = Int32(scenario.rawValue)
    let process = try processes.process(nil, &context)
    try load(process, &context)
    let thread = try newProgramThread(firstSignaled + number, of: process, &context)
    try spawn(Runner.self, thread, ThreadName("signals", Int(number)), priority: 120, &context).join(&context)
    let status: UInt64 = switch endProcess(process, &context) {
    case .exited(0): 1
    case .killed(let signal, _): UInt64(signal.rawValue) << 8 | 2
    default: 3
    }
    let wanted: UInt64 = switch scenario {
    case .badStack: UInt64(Signal.illegalInstruction.rawValue) << 8 | 2
    case .blockedFault, .ignoredFault: UInt64(Signal.segmentation.rawValue) << 8 | 2
    default: 1
    }
    let wrong = state.value.wrong.load(ordering: .relaxed)
    let right = wrong == 0 && status == wanted && state.value.done.load(ordering: .acquiring) == 1
    if !right {
        log("  signals, scenario \(number): check \(wrong &- 1), status \(hex: status), \(state.value.calls.load(ordering: .relaxed)) calls")
    }
    return right
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

@inline(never) private func test(_ context: inout Sleepable) throws(Errno) {
    let processes = try TestProcesses(mountNumber: 95, &context)
    let before = outstandingOfProcesses()
    report("a handler runs, and sigreturn puts every register back", try run(.registers, processes, &context))
    report("signals nest as their actions say", try run(.nested, processes, &context))
    report("a handler runs on the alternate stack", try run(.alternate, processes, &context))
    report("a frame with nowhere to go kills", try run(.badStack, processes, &context))
    report("a forged frame gains nothing", try run(.forged, processes, &context))
    let caught = try run(.faults, processes, &context)
    let blocked = try run(.blockedFault, processes, &context)
    let ignored = try run(.ignoredFault, processes, &context)
    report("a fault is its own signal", caught && blocked && ignored)
    report("sigfastblock holds signals back", try run(.fastBlock, processes, &context))
    report("signals' delivery leaves nothing", isNothingLeft(before, &context))
    processes.end(&context)
}

@inline(never) func testSignalDelivery(_ context: inout Sleepable) {
    do throws(Errno) {
        try state.start(State())
        try test(&context)
    } catch {
        log("  error \(error.rawValue)")
        report("signals' delivery", false)
    }
}
