// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Signals

// Which kind of program a process runs, and what the layer above does for each kind
// (docs/lld/process-lifecycle.md, The contract of a process). Nothing here asks which one it
// is, but to choose the format.

public enum Contract: UInt8, Sendable {
    case freebsd
    /// Threads that the kernel's tests at boot run as programs.
    case test
}

/// What a system call asks of its thread, beside its result, which is in the frame.
public enum CallEnding: Equatable, BitwiseCopyable, Sendable {
    case none
    /// `thr_exit`. The frame has a result all the same: the last thread's call returns.
    case thread
    /// `_exit`.
    case process(ExitStatus)
}

/// The functions for one contract: plain ones of the layer above.
public struct ProgramFormat {
    public typealias SystemCall =
        @convention(thin) (borrowing ProgramThread, inout Caller, inout Sleepable) -> CallEnding
    public typealias Trapped = @convention(thin) (borrowing ProgramThread, Trap, FaultRefusal?, inout Sleepable) -> Void
    public typealias Deliver = @convention(thin) (borrowing ProgramThread, TakenSignal, inout Sleepable) -> Void
    public typealias Exit = @convention(thin) (borrowing ProgramThread, ExitStatus, inout Sleepable) -> Void
    public typealias Released = @convention(thin) (borrowing ProgramThread, inout Sleepable) -> Void

    /// From the words in the frame to the result in the frame. What the thread has is lent.
    let systemCall: SystemCall
    /// A trap or a refused fault: which signal it gives, and that one posted. Nothing is lent.
    let trapped: Trapped
    /// A signal that the thread has taken, and that has a handler. Nothing is lent. It changes
    /// the thread's mask by `changeMask`, which passes on what is newly blocked, and uses
    /// `maskBefore` up.
    let deliver: Deliver
    /// Steps 2 to 8 of exit. The thread is its process's only one, gathers, and has emptied
    /// its `Caller`. It may sleep, and leaves the process's memory itself.
    let exit: Exit
    /// For the tests: a thread that ends has emptied its `Caller`, and is still on the list.
    /// Not optional: Swift 6.4.4 crashes on an optional `@convention(thin)` function here.
    let released: Released

    public init(
        systemCall: @escaping SystemCall, trapped: @escaping Trapped, deliver: @escaping Deliver,
        exit: @escaping Exit, released: @escaping Released
    ) {
        self.systemCall = systemCall
        self.trapped = trapped
        self.deliver = deliver
        self.exit = exit
        self.released = released
    }
}

private let freebsdFormat = Late<ProgramFormat>()
private let testFormat = Late<ProgramFormat>()

/// The kernel's one kind of program object.
public let programs = Late<Programs<ProgramThread>>()

/// Gives a contract its format. Once for each, at boot, before there is a program of it:
/// one whose contract has none is a panic. `EBUSY` for a second time.
public func setProgramFormat(of contract: Contract, _ format: consuming ProgramFormat) throws(Errno) {
    switch contract {
    case .freebsd: try freebsdFormat.start(format)
    case .test: try testFormat.start(format)
    }
}

/// Once, at boot. `EBUSY` for a second time.
public func startPrograms() throws(Errno) {
    try setSystemCallEntry { context in
        _ = programs.value.withCurrent { thread in thread.enterSystemCall(&context) }
    }
    try programs.start(Programs())
}

func format(of contract: Contract) -> ProgramFormat {
    switch contract {
    case .freebsd: freebsdFormat.value
    case .test: testFormat.value
    }
}
