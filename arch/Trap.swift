// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import KernelFoundation

public typealias TrapFrame = trap_frame

/// Why the CPU left what it was doing, in the same words on every ISA.
public enum Trap {
    case page(PageFault)
    case breakpoint
    case singleStep
    case illegalInstruction
    case arithmetic
    /// amd64 does not say where.
    case alignment(address: UInt64?)
    case machineCheck
    case nonMaskable
    case doubleFault
    case stackOverflow
    case systemCall
    case interrupt(InterruptSource)
    case unknown(code: UInt64, value: UInt64)
}

public struct PageFault {
    public enum Wanted: Sendable { case read, write, execute }

    public let address: UInt64
    public let wanted: Wanted
    public let isFromUser: Bool
    /// Whether there is a mapping, which forbids this. Nil: the CPU does not say.
    public let isPresent: Bool?

    public init(address: UInt64, wanted: Wanted, isFromUser: Bool, isPresent: Bool?) {
        self.address = address
        self.wanted = wanted
        self.isFromUser = isFromUser
        self.isPresent = isPresent
    }
}

public struct InterruptSource {
    /// amd64: the vector. arm64: 0 for IRQ and 1 for FIQ. riscv64: the cause.
    public let vector: UInt32
    public init(vector: UInt32) { self.vector = vector }
}

public enum Disposition { case handled, unhandled }

/// Who handles traps. Plain functions: they capture nothing.
///
/// Thin, or the compiler counts references to the empty context of each call.
public struct TrapHandlers {
    let interrupt: @convention(thin) (InterruptSource, inout TrapFrame, inout InInterrupt) -> Void
    let trap: @convention(thin) (Trap, inout TrapFrame, inout InInterrupt) -> Disposition
    let nonMaskable: @convention(thin) (inout TrapFrame) -> Void
    let beforeReturn: @convention(thin) (inout TrapFrame) -> Void

    /// `nonMaskable` gets no token, so it can take no lock, and it must not log.
    /// `beforeReturn` runs as a trap returns to code that had interrupts on. It may run
    /// other threads before it returns.
    public init(interrupt: @convention(thin) (InterruptSource, inout TrapFrame, inout InInterrupt) -> Void,
                trap: @convention(thin) (Trap, inout TrapFrame, inout InInterrupt) -> Disposition,
                nonMaskable: @convention(thin) (inout TrapFrame) -> Void,
                beforeReturn: @convention(thin) (inout TrapFrame) -> Void) {
        self.interrupt = interrupt
        self.trap = trap
        self.nonMaskable = nonMaskable
        self.beforeReturn = beforeReturn
    }
}

/// Until it is started, every trap is a panic.
public let trapHandlers = Late<TrapHandlers>()

/// What every port's `trap_enter` does once it has decoded the cause. Interrupts are masked.
/// `isOnThreadStack` is false on an emergency stack: no thread may be left there.
func deliver(_ trap: Trap, _ frame: inout TrapFrame, isOnThreadStack: Bool) {
    guard trapHandlers.isStarted else { stop(trap, frame) }
    // Read before a handler runs, which may change the frame.
    let mayBePreempted = frame.interruptsWereOn && isOnThreadStack
    if case .nonMaskable = trap {
        trapHandlers.value.nonMaskable(&frame)
        return
    }
    // Sound: this is where interrupts and other traps enter the kernel.
    var context = unsafe InInterrupt()
    if case .interrupt(let source) = trap {
        trapHandlers.value.interrupt(source, &frame, &context)
    } else if trapHandlers.value.trap(trap, &frame, &context) == .unhandled {
        stop(trap, frame)
    }
    if mayBePreempted { trapHandlers.value.beforeReturn(&frame) }
}

/// Swift's own checks end here too: they are trap instructions, and the first address of the
/// backtrace says which one.
private func stop(_ trap: Trap, _ frame: TrapFrame) -> Never {
    func panicHere(_ message: borrowing Message) -> Never {
        panic(message, trappedAt: frame.programCounter, frame: frame.framePointer)
    }
    switch trap {
    case .page(let fault):
        let verb: StaticString = switch fault.wanted { case .read: "reading"; case .write: "writing"; case .execute: "executing" }
        panicHere("page fault, \(verb) \(hex: fault.address)")
    case .breakpoint: panicHere("breakpoint, or a check of the compiler's")
    case .singleStep: panicHere("single step")
    case .illegalInstruction: panicHere("illegal instruction, or a check of the compiler's")
    case .arithmetic: panicHere("arithmetic trap")
    case .alignment(let address): panicHere("misaligned access to \(hex: address ?? 0)")
    case .machineCheck: panicHere("machine check")
    case .nonMaskable: panicHere("non-maskable interrupt")
    case .doubleFault: panicHere("double fault")
    case .stackOverflow: stackOverflowPanic(trappedAt: frame.programCounter, frame: frame.framePointer)
    case .systemCall: panicHere("system call")
    case .interrupt(let source): panicHere("interrupt \(source.vector) before there are handlers")
    case .unknown(let code, let value): panicHere("unknown trap \(hex: code), value \(hex: value)")
    }
}

extension trap_frame {
    public var programCounter: UInt64 {
        #if arch(x86_64)
        rip
        #elseif arch(arm64)
        elr
        #elseif arch(riscv64)
        sepc
        #endif
    }

    public var framePointer: UInt64 {
        #if arch(x86_64)
        rbp
        #elseif arch(arm64)
        x.29
        #elseif arch(riscv64)
        s.0
        #endif
    }

    /// Whether the interrupted code had interrupts on.
    public var interruptsWereOn: Bool {
        #if arch(x86_64)
        rflags & 0x200 != 0
        #elseif arch(arm64)
        spsr & 0x80 == 0
        #elseif arch(riscv64)
        sstatus & 0x20 != 0
        #endif
    }
}

/// Where the frame of each CPU is that was stopped, by a panic or the debugger.
nonisolated(unsafe) private var stoppedFrames = InlineArray<256, UInt>(repeating: 0)

/// The address of its frame, or 0. Only once that CPU has said that it stopped.
public func stoppedFrame(of cpu: UInt32) -> UInt {
    stoppedFrames[Int(cpu)]
}

/// Called by the CPU that stops, for itself, before it says so.
@unsafe public func setStoppedFrame(of cpu: UInt32, to frame: UInt) {
    stoppedFrames[Int(cpu)] = frame
}
