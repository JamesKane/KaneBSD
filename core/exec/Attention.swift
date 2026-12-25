// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What a program's thread is asked to look at (docs/lld/syscall-path.md, Waiting, signals and
// restarts). `ThreadCore.attention` has these bits.

public struct Attention: BitFlags {
    public let rawValue: UInt64
    @inline(__always) public init(rawValue: UInt64) { self.rawValue = rawValue }
    @inline(__always) init(_ rawValue: UInt64) { self.rawValue = rawValue }

    /// A signal may be there for it.
    public static var signal: Attention { Attention(1) }
    /// The process stops, or its threads are gathered at the boundary.
    public static var stop: Attention { Attention(2) }
    /// The thread ends.
    public static var end: Attention { Attention(4) }
    /// A debugger wants it.
    public static var traced: Attention { Attention(8) }
    /// It has an old signal mask to put back. Only the thread itself sets this one.
    public static var mask: Attention { Attention(16) }
}

extension EndsFor {
    /// The bits that end such a wait. *Mask* is in none: a thread that has it may wait.
    public var bits: UInt64 {
        switch self {
        case .never: 0
        case .end: Attention.end.rawValue
        case .signals:
            Attention.signal.rawValue | Attention.stop.rawValue | Attention.end.rawValue | Attention.traced.rawValue
        }
    }
}

/// What a thread does whose wait was ended for its attention.
public enum Look: Equatable, Sendable {
    /// Nothing was left to act on: wait again, with the same deadline.
    case waitAgain
    case interrupted(restart: Bool)
}

/// What a thread does at the boundary once nothing asks for it.
public enum Boundary: Equatable, Sendable {
    /// Look at `attention` again, and leave to the program if it is 0.
    case goOn
    /// The thread has ended all it had. `endCurrentThread` is next.
    case neverAgain
}

// MARK: Asking and answering

extension Exec {
    /// Asks `thread` to look at `bits`: sets them, ends its wait if one of them may, and
    /// else, if it runs on another CPU, interrupts that one. The caller sees to it that the
    /// thread stays, as the process's lock does. A call that is late may end the next wait,
    /// which does no harm, since the thread looks why.
    public func post(_ bits: Attention, to thread: ThreadRef, _ context: inout Spinning) {
        precondition(bits & .mask == .none, "only the thread itself sets mask")
        // Sequentially consistent, as the three below: either this sees that the thread is
        // going to sleep, or runs, or the thread sees the bits (`wait`, `reschedule`).
        _ = world[thread].attention.or(bits.rawValue, .sequentiallyConsistent)
        let word = world[thread].wait.load(.sequentiallyConsistent)
        if WaitState.mask(word) & bits.rawValue != 0 && endWait(thread, word, as: .interrupted) {
            return makeReady(thread, &context)
        }
        // It looks before it leaves to its program, and an interrupt makes it come by.
        if let cpu = CpuField.cpu(world[thread].onCpu.load(.sequentiallyConsistent)), cpu != world.cpu(&context) {
            world.interrupt(cpu, .reschedule)
        }
    }

    // The running thread's own.

    public func ownAttention() -> Attention {
        Attention(world[world.currentThread()].attention.load(.sequentiallyConsistent))
    }

    public func setOwnAttention(_ bits: Attention) {
        _ = world[world.currentThread()].attention.or(bits.rawValue, .sequentiallyConsistent)
    }

    /// Before the thread looks at what the bits stand for, so that a poster who comes later
    /// sets them again. What that is, a lock guards, or it is read sequentially consistent.
    public func clearOwnAttention(_ bits: Attention) {
        _ = world[world.currentThread()].attention.and(~bits.rawValue, .sequentiallyConsistent)
    }
}

#if hasFeature(Embedded)
/// `Exec.post`.
public func postAttention(_ bits: Attention, to thread: ThreadRef, _ context: inout Spinning) {
    Exec(KernelWorld()).post(bits, to: thread, &context)
}

public func ownAttention() -> Attention { Exec(KernelWorld()).ownAttention() }
public func setOwnAttention(_ bits: Attention) { Exec(KernelWorld()).setOwnAttention(bits) }
public func clearOwnAttention(_ bits: Attention) { Exec(KernelWorld()).clearOwnAttention(bits) }
#endif
