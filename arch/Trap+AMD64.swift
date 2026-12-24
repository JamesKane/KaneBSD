// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import ArchC
import KernelFoundation

/// trap.S calls this with the frame it has filled, with interrupts masked.
@c @implementation
public func trap_enter(_ frame: UnsafeMutablePointer<trap_frame>) {
    // Sound: the frame is on this stack, and nothing else names it until this returns.
    unsafe handle(&frame.pointee)
}

private func handle(_ frame: inout TrapFrame) {
    // Before the handlers: the code that faults says where it goes on.
    if frame.trapno == 14, frame.cs & 3 == 0 {
        let resume = amd64_fixup(frame.rip)
        if resume != 0 {
            frame.rip = resume
            return
        }
    }
    deliver(decode(frame), &frame, isOnThreadStack: amd64_on_emergency_stack() == 0)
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
    default: return .unknown(code: UInt64(frame.trapno), value: frame.err)
    }
}
#endif
