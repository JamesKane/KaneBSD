// SPDX-License-Identifier: BSD-2-Clause
#if arch(riscv64)
import ArchC
import KernelFoundation

/// Where trap.S arrives, with the frame that it saved. Interrupts are masked. `overflowed`:
/// the frame is on the emergency stack, since the stack had no room for it.
@c @implementation
public func trap_enter(_ frame: UnsafeMutablePointer<trap_frame>, _ overflowed: UInt64) {
    // Sound: trap.S passes the frame that it has just written on this stack, and it stays
    // until this returns. Nothing else has it.
    let (trap, resumed) = unsafe enter(&frame.pointee, overflowed: overflowed != 0)
    // Sound: the same.
    if !resumed { unsafe deliver(trap, frame, isOnThreadStack: riscv_on_emergency_stack() == 0) }
}

/// What comes before the handlers. True: that was all.
private func enter(_ frame: inout TrapFrame, overflowed: Bool) -> (Trap, Bool) {
    // The entry and the exit have half of the registers in the area. Nothing can go on from here.
    if frame.sepc >= riscv_address_of_trap_code_start(), frame.sepc < riscv_address_of_trap_code_end() {
        panic("trap in the trap entry or exit, cause \(hex: frame.scause), value \(hex: frame.stval)",
              trappedAt: frame.sepc, frame: frame.s.0)
    }
    if overflowed {
        withUnsafeMutablePointer(to: &frame) { frame in
            // Sound: the frame, which this function holds and does not touch meanwhile.
            unsafe deliver(.stackOverflow, frame, isOnThreadStack: false)
        }
        stackOverflowPanic(trappedAt: frame.sepc, frame: frame.s.0)
    }
    let trap = decode(cause: frame.scause, value: frame.stval, status: frame.sstatus)
    if frame.sstatus & UInt64(RISCV_SSTATUS_SPP) == 0 { return (trap, false) }
    if user_copy_holds(frame.sepc) {
        switch copyTrap(trap) {
        case .retry: return (trap, true)
        case .fail: break
        case .deliver: return (trap, false)
        }
    }
    if case .page = trap {
        let resume = riscv_fixup(frame.sepc)
        if resume != 0 {
            frame.sepc = resume
            return (trap, true)
        }
    }
    return (trap, false)
}

/// The causes of the privileged architecture's table of scause.
private func decode(cause: UInt64, value: UInt64, status: UInt64) -> Trap {
    if cause >> 63 != 0 {
        return .interrupt(InterruptSource(vector: UInt32(truncatingIfNeeded: cause)))
    }
    func page(_ wanted: PageFault.Wanted) -> Trap {
        let isFromUser = status & UInt64(RISCV_SSTATUS_SPP) == 0
        return .page(PageFault(address: value, wanted: wanted, isFromUser: isFromUser, isPresent: nil))
    }
    switch cause {
    case 0, 4, 6: return .alignment(address: value)
    case 2: return .illegalInstruction
    case 3: return .breakpoint
    case 8: return .systemCall
    case 12: return page(.execute)
    case 13: return page(.read)
    case 15: return page(.write)
    default: return .unknown(code: cause, value: value)  // 1, 5, 7: access faults
    }
}
#endif
