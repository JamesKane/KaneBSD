// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

// The program's side of a thread (docs/lld/syscall-path.md, The program thread's record).

/// What a switch and a fault need of the program that a thread runs. All 0 for a thread of
/// the kernel's own. Only the thread itself changes it, with interrupts masked.
public struct UserSide: ~Copyable {
    /// The area for the registers that the kernel does not use.
    public let registers = Atomic<UInt64>(0)
    /// The address of the `UserRoot` of the program's page tables.
    public let root = Atomic<UInt64>(0)
    /// Where its `AddressSpace` is. The `Use` that the thread's program has keeps it there.
    public let space = Atomic<UInt64>(0)
    /// Not 0: the way back must load every register from the frame.
    public let isFull = Atomic<UInt64>(0)
    /// The program's object, with a reference in it.
    fileprivate let program = Atomic<UInt64>(0)
    init() {}
}

/// The layer above's part of a thread that runs a program. It is ended before the thread is,
/// with no context.
public protocol ProgramObject: Counted, ~Copyable {
    /// The running thread was asked for in a wait, and holds nothing that `EndsFor` forbids.
    static func lookAtAttention(_ object: borrowing Self, _ context: inout Sleepable) -> Look
    /// The running thread is about to leave to its program, and `attention` is not 0.
    static func returnToUser(_ object: borrowing Self, _ context: inout Sleepable) -> Boundary
}

private typealias LookCode = @convention(thin) (UInt64, inout Sleepable) -> Look
private typealias BoundaryCode = @convention(thin) (UInt64, inout Sleepable) -> Boundary
private typealias DropCode = @convention(thin) (UInt64) -> Void
private struct ThickLook { let function: (UInt64, inout Sleepable) -> Look }
private struct ThickBoundary { let function: (UInt64, inout Sleepable) -> Boundary }
private struct ThickDrop { let function: (UInt64) -> Void }

private let lookCode = Atomic<UInt>(0)
private let boundaryCode = Atomic<UInt>(0)
private let dropCode = Atomic<UInt>(0)

private func current() -> UnsafePointer<Thread> {
    // Sound: the running thread, which is there while it runs.
    unsafe KernelWorld().thread(KernelWorld().currentThread())
}

/// The one kind of object that threads with a program have. There is one of these in the
/// kernel, and only through it is an object given to a thread or lent again: so its type is
/// right without a check.
public struct Programs<Object: ProgramObject & ~Copyable>: ~Copyable, Sendable {
    /// `EBUSY` for a second one.
    public init() throws(Errno) {
        let look = ThickLook(function: { address, context in
            // Sound: `lookAtAttention` passes the running thread's object, which stays until
            // that thread ends.
            Object.lookAtAttention(unsafe UnsafePointer<Object>(bitPattern: UInt(address))!.pointee, &context)
        })
        let boundary = ThickBoundary(function: { address, context in
            // Sound: the same, for `returnToUser`.
            Object.returnToUser(unsafe UnsafePointer<Object>(bitPattern: UInt(address))!.pointee, &context)
        })
        let drop = ThickDrop(function: { address in
            // Sound: `endCurrentThread` took it out of its place, with the reference in it.
            _ = unsafe Ref<Object>(adopting: UInt(address))
        })
        // Sound: a function value is its code and its context, here two words.
        let first = unsafe unsafeBitCast(look, to: (UInt, UInt).self)
        // Sound: the same.
        let second = unsafe unsafeBitCast(boundary, to: (UInt, UInt).self)
        // Sound: the same.
        let third = unsafe unsafeBitCast(drop, to: (UInt, UInt).self)
        precondition(first.1 == 0 && second.1 == 0 && third.1 == 0, "a program's function that captures")
        // Relaxed: an object is given to a thread only through what this makes, and so after it.
        guard lookCode.compareExchange(expected: 0, desired: first.0, ordering: .relaxed).exchanged else { throw .EBUSY }
        boundaryCode.store(second.0, ordering: .relaxed)
        dropCode.store(third.0, ordering: .relaxed)
    }

    /// The running thread has `object` from now on. Once in its life.
    public borrowing func give(_ object: consuming Ref<Object>) {
        // Sound: the running thread's own field.
        let old = unsafe current().pointee.user.program.exchange(UInt64(object.leak()), ordering: .relaxed)
        precondition(old == 0, "a thread gets a second program")
    }

    /// Nil for a thread of the kernel's own, such as the ender.
    public borrowing func withCurrent<R: ~Copyable, E: Error>(_ body: (borrowing Object) throws(E) -> R) throws(E) -> R? {
        // Sound: the running thread's own field.
        let address = unsafe current().pointee.user.program.load(ordering: .relaxed)
        if address == 0 { return nil }
        // Sound: `give` wrote it, so it is an Object, and it stays until this thread ends.
        return try unsafe body(UnsafePointer<Object>(bitPattern: UInt(address))!.pointee)
    }
}

/// Whether the running thread has a program. Others have no attention to pay.
public func hasProgram() -> Bool {
    // Sound: the running thread's own field.
    unsafe current().pointee.user.program.load(ordering: .relaxed) != 0
}

/// Asks the layer above what a wait's early end means.
public func lookAtAttention(_ context: inout Sleepable) -> Look {
    // Sound: the running thread's own field.
    let object = unsafe current().pointee.user.program.load(ordering: .relaxed)
    precondition(object != 0, "a kernel's thread is asked for")
    // Sound: written by `Programs`, for the type of every object there is.
    let code = unsafe unsafeBitCast(lookCode.load(ordering: .relaxed), to: LookCode.self)
    return code(object, &context)
}

/// Lets the layer above do what `attention` asks for, on the way back to the program.
public func returnToUser(_ context: inout Sleepable) -> Boundary {
    // Sound: the running thread's own field.
    let object = unsafe current().pointee.user.program.load(ordering: .relaxed)
    precondition(object != 0, "a kernel's thread returns to a program")
    // Sound: written by `Programs`, for the type of every object there is.
    let code = unsafe unsafeBitCast(boundaryCode.load(ordering: .relaxed), to: BoundaryCode.self)
    return code(object, &context)
}

/// The end of a thread that does not return from its `run`: one that has a program. Its
/// object is dropped first, and nothing of the thread is used after that.
public func endCurrentThread(_ context: consuming Sleepable) -> Never {
    // Sound: the running thread, whose own reference keeps it until its last switch.
    let thread = unsafe current()
    withInterruptsMasked { _ in
        // Sound: the same. No handler sees a part of it.
        unsafe thread.pointee.user.space.store(0, ordering: .relaxed)
        // Sound: the same.
        precondition(unsafe thread.pointee.user.root.load(ordering: .relaxed) == 0, "a thread ends in its program's memory")
    }
    // Sound: the same.
    let object = unsafe thread.pointee.user.program.exchange(0, ordering: .relaxed)
    if object != 0 {
        // Sound: written by `Programs`, for the type of every object there is.
        unsafe unsafeBitCast(dropCode.load(ordering: .relaxed), to: DropCode.self)(object)
    }
    // Sound: the same.
    unsafe exitThread(thread.pointee, context)
}
