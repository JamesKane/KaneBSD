// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// A program's thread in the kernel: what brought it, and the way back (docs/lld/
// syscall-path.md, The steps, and The way back to a program).

/// The function of the layer above that a program's system call goes to. It runs on the
/// thread with interrupts on and nothing held, reads and answers by `withUserFrame`, and
/// returns so.
private struct SystemCalls {
    let entry: @convention(thin) (inout Sleepable) -> Void
}

private let systemCalls = Late<SystemCalls>()

/// Once, before there is a program. `EBUSY` for a second one.
public func setSystemCallEntry(_ entry: @convention(thin) (inout Sleepable) -> Void) throws(Errno) {
    try systemCalls.start(SystemCalls(entry: entry))
}

/// What `arch` calls from here on for a program's traps and for the copies' faults.
func startUserTraps() throws(Errno) {
    try userTrapHandlers.start(UserTrapHandlers(trap: programTrapped, interrupted: programInterrupted,
                                                copyFault: copyFaulted))
}

/// A system call, fault or other trap of a program, with interrupts masked.
private func programTrapped(_ trap: Trap) {
    // Sound: the thread has entered the kernel from its program, and holds nothing.
    var context = unsafe Sleepable()
    enableInterrupts()
    switch trap {
    case .systemCall:
        if systemCalls.isStarted {
            systemCalls.value.entry(&context)
            precondition(!interrupts_masked(), "a system call returns with interrupts masked")
            precondition(heldLocks().isEmpty, "a system call returns with a lock that sleeps")
        } else {
            programDidTrap(trap, nil, &context)
        }
    case .page(let fault):
        if let refusal = resolveFault(fault, &context) { programDidTrap(trap, refusal, &context) }
    default:
        programDidTrap(trap, nil, &context)
    }
    leave(&context)
}

/// An interrupt came while a program ran, and its handler has returned. Interrupts are masked.
private func programInterrupted() {
    // What the interrupt asked for, and random preemption.
    Exec(KernelWorld()).beforeReturn()
    // Sound: as in `programTrapped`.
    var context = unsafe Sleepable()
    leave(&context)
}

/// A copy faulted at a program's address. The copy was given a `Sleepable`, so its caller may
/// sleep. Interrupts are masked, and were on where the fault was.
private func copyFaulted(_ fault: PageFault) -> Bool {
    // Sound: `AddressSpace`'s copies have checked that nothing is held that a fault may need.
    var context = unsafe Sleepable()
    enableInterrupts()
    let refusal = resolveFault(fault, &context)
    _ = interrupts_mask()
    return refusal == nil
}

private func runningThread() -> UnsafePointer<Thread> {
    // Sound: the running thread, which is there while it runs.
    unsafe KernelWorld().thread(KernelWorld().currentThread())
}

private func runningStackTop() -> UInt64 {
    // Sound: the running thread's own.
    unsafe runningThread().pointee.stackTop.load(ordering: .relaxed)
}

/// Does what is to be done before the program runs again, and returns with interrupts masked,
/// ready for it. Does not return for a thread that has ended all it had.
private func leave(_ context: inout Sleepable) {
    let exec = Exec(KernelWorld())
    while true {
        _ = interrupts_mask()
        let may = withInterruptsMasked { masked in exec.mayLeave(&masked) }
        if may {
            if withUserFrame({ $0.isReturnable }) { return }
            enableInterrupts()
            // Stock's answer to a program counter that is no address: a protection fault.
            programDidTrap(.unknown(code: 13, value: 0), nil, &context)
            continue
        }
        enableInterrupts()
        if ownAttention() == .none { continue }
        // Sound: nothing is held, and this stack is given up if it does not come back.
        if returnToUser(&context) == .neverAgain { endCurrentThread(unsafe Sleepable()) }
    }
}

/// Runs the program of the running thread, which has its object, its registers, its frame and
/// its memory. Does not return: the thread comes back by trapping.
public func enterProgram(_ context: consuming Sleepable) -> Never {
    var context = context
    precondition(hasProgram(), "a thread without a program enters one")
    // Sound: the running thread's own.
    precondition(unsafe runningThread().pointee.user.registers.load(ordering: .relaxed) != 0,
                 "a program is entered without its registers")
    leave(&context)
    // Sound: this thread's stack, and interrupts are masked.
    unsafe returnToProgram(stackTop: runningStackTop())
}

/// The frame of the running thread's program, for `body` alone.
public func withUserFrame<R: ~Copyable>(_ body: (inout UserFrame) -> R) -> R {
    // Sound: the running thread, which is there while it runs.
    let thread = unsafe runningThread()
    // Sound: the running thread's own, which only it uses.
    let lent = unsafe thread.pointee.user.isFrameLent.exchange(1, ordering: .relaxed)
    precondition(lent == 0, "the frame is lent twice")
    // Sound: the same.
    defer { unsafe thread.pointee.user.isFrameLent.store(0, ordering: .relaxed) }
    // Sound: the top of the running thread's stack, which is kept for this and lent once.
    return unsafe body(&UserFrame.pointer(stackTop: runningStackTop()).pointee)
}

// MARK: The registers that the kernel does not use

/// The running thread has `registers` from now on, and the CPU has what is in them. Once.
public func giveUserRegisters(_ registers: consuming UserRegisters) {
    let area = registers.leak()
    // Sound: the running thread, which is there while it runs.
    let thread = unsafe runningThread()
    withInterruptsMasked { _ in
        // Sound: the running thread's own, and no switch is in the middle of this.
        let old = unsafe thread.pointee.user.registers.exchange(area, ordering: .relaxed)
        precondition(old == 0, "a thread gets a second set of registers")
        // Sound: just stored, and this thread is on this CPU.
        unsafe enterUser(area)
    }
}

/// `body` with the area of the running thread, which has in it what the CPU has, and which the
/// CPU gets afterwards if `loads`. Interrupts stay masked, so nothing is allocated there.
private func withOwnRegisters(loads: Bool, _ body: (inout UserRegisters) -> Void) {
    // Sound: the running thread, which is there while it runs.
    let thread = unsafe runningThread()
    withInterruptsMasked { _ in
        // Sound: the running thread's own.
        let area = unsafe thread.pointee.user.registers.load(ordering: .relaxed)
        precondition(area != 0, "a thread without a program's registers")
        // Sound: its area, and this thread is on this CPU.
        unsafe leaveUser(area)
        // Sound: the same, taken for the call and given back below.
        var registers = unsafe UserRegisters(adopting: area)
        body(&registers)
        _ = registers.leak()
        // Sound: the same.
        if loads { unsafe enterUser(area) }
    }
}

/// For `fork`, a new thread and a signal frame: what the program's registers are now.
public func copyOwnUserRegisters(into other: inout UserRegisters) {
    withOwnRegisters(loads: false) { other.copy(from: $0) }
}

/// `body` with the running thread's registers that are in no frame, in its area as the CPU
/// has them. For a signal's frame: the area stays as it is while the thread runs in the
/// kernel, which uses none of them, so `body` may sleep. A switch saves the same again.
public func withOwnRegisterState<R, E: Error>(_ body: (borrowing UserRegisters) throws(E) -> R) throws(E) -> R {
    withOwnRegisters(loads: false) { _ in }
    // Sound: the running thread, which is there while it runs.
    let thread = unsafe runningThread()
    // Sound: the running thread's own.
    let area = unsafe thread.pointee.user.registers.load(ordering: .relaxed)
    // Sound: its area, which stays as long as the thread. It is given back below, unended.
    let registers = unsafe UserRegisters(adopting: area)
    do throws(E) {
        let result = try body(registers)
        _ = registers.leak()
        return result
    } catch {
        _ = registers.leak()
        throw error
    }
}

/// The running thread's floating point state becomes a new program's.
public func startOwnFloatingState() {
    withOwnRegisters(loads: true) { $0.startFloatingState() }
}

/// For `sigreturn`.
public func setOwnUserRegisters(from other: borrowing UserRegisters) {
    withOwnRegisters(loads: true) { $0.copy(from: other) }
}

/// For `execve`.
public func resetOwnUserRegisters() {
    withOwnRegisters(loads: true) { $0.reset() }
}

// MARK: Its memory

/// The running thread takes the kernel's root, which needs nothing kept: for a thread that
/// ends.
public func leaveProgramMemory() {
    // Sound: no root and no space, so there is nothing that must stay.
    unsafe setOwnProgramRoot(0, space: 0)
}

/// The running thread goes to other memory, for `execve` and exit: `root` is the address of a
/// `UserRoot`, `space` what `UserSide.space` says, both 0 for none. The root must stay until
/// no thread has it.
@unsafe public func setOwnProgramRoot(_ root: UInt64, space: UInt64) {
    // Sound: the running thread, which is there while it runs.
    let thread = unsafe runningThread()
    withInterruptsMasked { masked in
        // Sound: the running thread's own, and a switch that comes later loads the new one.
        let old = unsafe thread.pointee.user.root.load(ordering: .relaxed)
        // Sound: the same.
        unsafe thread.pointee.user.root.store(root, ordering: .relaxed)
        // Sound: the same.
        unsafe thread.pointee.user.space.store(space, ordering: .relaxed)
        switchSpace(from: old, to: root, &masked)
    }
}
#endif
