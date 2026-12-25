// SPDX-License-Identifier: BSD-2-Clause
#if arch(arm64) && hasFeature(Embedded)
import ArchC
import KernelFoundation

/// Where trap.S arrives, with the registers saved and everything masked.
@c @implementation
public func trap_enter(_ frame: UnsafeMutablePointer<trap_frame>, _ kind: UInt64, _ onEmergencyStack: UInt64) {
    // Sound: trap.S passes the frame that it made on this stack, which nothing else uses.
    let trap = unsafe decode(kind, frame.pointee)
    // Sound: as above.
    if unsafe handleKernel(trap, &frame.pointee) { return }
    // Sound: as above.
    unsafe deliver(trap, frame, isOnThreadStack: onEmergencyStack == 0)
    // The interrupted stack pointer is bad, so nothing can go back to it.
    if kind >= UInt64(TRAP_STACK_OVERFLOW) {
        // Sound: as above.
        let (address, framePointer) = unsafe (frame.pointee.elr, frame.pointee.framePointer)
        panic("a bad stack cannot be resumed", trappedAt: address, frame: framePointer)
    }
}

/// What the kernel's own code asks for before the handlers. True: that was all.
private func handleKernel(_ trap: Trap, _ frame: inout TrapFrame) -> Bool {
    if frame.spsr & 0xf == 0 { return false }
    if user_copy_holds(frame.elr) {
        switch copyTrap(trap) {
        case .retry: return true
        case .fail: break
        case .deliver: return false
        }
    }
    // The code that faults says where it goes on.
    if case .page = trap, let next = fixup(for: frame.elr) {
        frame.elr = next
        return true
    }
    return false
}

/// Where a fault at `address` goes on, if the .fixups section has it.
private func fixup(for address: UInt64) -> UInt64? {
    var index: UInt64 = 0
    var from: UInt64 = 0
    var to: UInt64 = 0
    // Sound: both are locals, and only written.
    while unsafe arm64_fixup(index, &from, &to) {
        if from == address { return to }
        index += 1
    }
    return nil
}

private func decode(_ kind: UInt64, _ frame: trap_frame) -> Trap {
    let unknown = Trap.unknown(code: frame.esr, value: frame.far)
    switch kind {
    case UInt64(TRAP_STACK_OVERFLOW): return .stackOverflow
    case UInt64(TRAP_STACK_MISALIGNED): return .alignment(address: frame.sp)
    case 5, 9: return .interrupt(InterruptSource(vector: 0))
    case 6, 10: return .interrupt(InterruptSource(vector: 1))
    // SError: something went wrong with an access, some time ago.
    case 7, 11: return .machineCheck
    case 4, 8: break
    default: return unknown
    }
    // The exception class of ESR_EL1.
    switch frame.esr >> 26 & 0x3f {
    // No such instruction, floating point, a system register or SVE that is not allowed.
    case 0x00, 0x07, 0x18, 0x19: return .illegalInstruction
    case 0x15: return .systemCall
    case 0x20: return abort(frame, isInstruction: true, isFromUser: true) ?? unknown
    case 0x21: return abort(frame, isInstruction: true, isFromUser: false) ?? unknown
    case 0x22: return .alignment(address: frame.far)
    case 0x24: return abort(frame, isInstruction: false, isFromUser: true) ?? unknown
    case 0x25: return abort(frame, isInstruction: false, isFromUser: false) ?? unknown
    case 0x26: return .alignment(address: frame.sp)
    case 0x2c: return .arithmetic
    // Hardware breakpoint, watchpoint, and BRK.
    case 0x30, 0x31, 0x34, 0x35, 0x3c: return .breakpoint
    case 0x32, 0x33: return .singleStep
    default: return unknown
    }
}

private func abort(_ frame: trap_frame, isInstruction: Bool, isFromUser: Bool) -> Trap? {
    let status = frame.esr & 0x3f
    if status == 0x21 { return .alignment(address: frame.far) }
    // A synchronous external abort, or a parity error.
    if status >= 0x10 && status < 0x20 { return .machineCheck }
    guard status < 0x10 else { return nil }
    // Bit 6: a write. Bit 8: it was cache maintenance, which only reads for our purpose.
    let wanted: PageFault.Wanted = isInstruction ? .execute : frame.esr & (1 << 6 | 1 << 8) == 1 << 6 ? .write : .read
    let isPresent: Bool? = switch status >> 2 {
    case 1: false
    case 2, 3: true
    default: nil
    }
    return .page(PageFault(address: frame.far, wanted: wanted, isFromUser: isFromUser, isPresent: isPresent))
}
#endif
