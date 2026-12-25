// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import ArchC
import KernelFoundation

/// trap.S calls this with the frame it has filled, with interrupts masked.
@c @implementation
public func trap_enter(_ frame: UnsafeMutablePointer<trap_frame>) {
    // Sound: the frame is on this stack, and nothing else names it until this returns.
    let (trap, resumed) = unsafe handleKernel(&frame.pointee)
    // Sound: the same.
    if !resumed { unsafe deliver(trap, frame, isOnThreadStack: amd64_on_emergency_stack() == 0) }
}

/// What the kernel's own code asks for before the handlers. True: that was all.
private func handleKernel(_ frame: inout TrapFrame) -> (Trap, Bool) {
    let trap = decode(frame)
    if frame.cs & 3 != 0 { return (trap, false) }
    // A program's `syscall` with TF set may trap at the kernel's first instruction, on some
    // CPUs: SFMASK has cleared TF for what follows.
    if case .singleStep = trap, frame.rip == amd64_syscall_address() {
        frame.rflags &= ~0x100
        return (trap, true)
    }
    let isCopy = user_copy_holds(frame.rip)
    if isCopy {
        switch copyTrap(trap) {
        case .retry: return (trap, true)
        case .fail: break
        case .deliver: return (trap, false)
        }
    }
    // The code that faults says where it goes on.
    if frame.trapno == 14 {
        let resume = amd64_fixup(frame.rip)
        if resume != 0 {
            frame.rip = resume
            return (trap, true)
        }
    }
    return (trap, false)
}

private func decode(_ frame: TrapFrame) -> Trap {
    switch frame.trapno {
    case 0, 4, 16, 19: return .arithmetic
    case 1: return .singleStep
    case 2: return .nonMaskable
    case 3: return .breakpoint
    case 6: return .illegalInstruction
    case 8:
        // The CPU could not push. It was a stack overflow when %rsp is in a guard, or so
        // close above one that a push goes into it: bit 14 is clear there.
        let guardBit = StackSlot.stackSize
        let isOverflow = frame.cs & 3 == 0 && (frame.rsp & guardBit == 0 || (frame.rsp &- 64) & guardBit == 0)
        return isOverflow ? .stackOverflow : .doubleFault
    case 14:
        let code = frame.err
        let wanted: PageFault.Wanted = code & 0x10 != 0 ? .execute : code & 2 != 0 ? .write : .read
        return .page(PageFault(address: frame.addr, wanted: wanted, isFromUser: code & 4 != 0, isPresent: code & 1 != 0))
    case 17: return .alignment(address: nil)
    case 18: return .machineCheck
    case 32...255: return .interrupt(InterruptSource(vector: frame.trapno))
    case UInt32(AMD64_SYSCALL_VECTOR): return .systemCall
    default: return .unknown(code: UInt64(frame.trapno), value: frame.err)
    }
}
#endif
