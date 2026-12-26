// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Signals
import Synchronization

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

/// Which parts of a new program go to random places: stock's `kern.elf64.aslr`, whose names
/// the loader's variables have.
public struct Randomisation: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `enable`: a program that has a fixed place has its other parts moved.
    public static var enable: Randomisation { Randomisation(rawValue: 1) }
    /// `pie_enable`: a position independent one is moved too.
    public static var positionIndependent: Randomisation { Randomisation(rawValue: 2) }
    /// `stack` and `shared_page`.
    public static var stack: Randomisation { Randomisation(rawValue: 4) }
    public static var sharedPage: Randomisation { Randomisation(rawValue: 8) }
    public static var all: Randomisation { .enable | .positionIndependent | .stack | .sharedPage }
}

/// What holds for programs that start from now on. Stock's default is all of it; the boot and
/// the tests turn it off, so that what a program says is the same each time.
public let programRandomisation = Atomic<UInt32>(Randomisation.all.rawValue)

/// What a format is told of the program whose start it makes, beside its space and what it
/// is given. Addresses are the program's.
public struct ProgramStart: BitwiseCopyable, Sendable {
    /// Where it begins: the interpreter's entry, if it has one.
    public var entry: UInt64 = 0
    /// The program's own entry.
    public var programEntry: UInt64 = 0
    public var programHeaders: UInt64 = 0
    public var headerCount: Int = 0
    /// Where the interpreter is, or else the program's base.
    public var base: UInt64 = 0
    /// `e_flags`.
    public var flags: UInt32 = 0
    /// `PT_GNU_STACK`: its protection as `PROT_*`, 0 without the header.
    public var stackProtection: UInt8 = 0
    /// The most that the stack may grow to, in bytes, a multiple of a page.
    public var stackSize: UInt64 = 0
    /// `RLIMIT_STACK` as the program has it.
    public var stackLimit: UInt64 = 0
    /// Where the largest data segment would end: what has no place of its own goes from there.
    public var heapEnd: UInt64 = 0
    /// What holds for this program.
    public var randomise = Randomisation(rawValue: 0)
    public init() {}
}

/// The functions for one contract: plain ones of the layer above.
public struct ProgramFormat {
    public typealias SystemCall =
        @convention(thin) (borrowing ProgramThread, inout Caller, inout Sleepable) -> CallEnding
    public typealias Trapped = @convention(thin) (borrowing ProgramThread, Trap, FaultRefusal?, inout Sleepable) -> Void
    public typealias Deliver = @convention(thin) (borrowing ProgramThread, TakenSignal, inout Sleepable) -> Void
    public typealias Released = @convention(thin) (borrowing ProgramThread, inout Sleepable) -> Void

    /// The start of a new program, at `execve`'s step 5: maps its stack and the page that
    /// it returns from signals through, writes what it finds there, and sets **every**
    /// starting register. Returns where the code that ends a handler is. An error kills the
    /// process, whose old program is gone.
    public typealias Start = @convention(thin) (
        inout ProgramStart, inout ProgramArguments, borrowing Table<UInt8>, borrowing Use<AddressSpace>,
        inout TrapFrame, inout Sleepable
    ) throws(Errno) -> UInt64

    /// From the words in the frame to the result in the frame. What the thread has is lent.
    let systemCall: SystemCall
    /// A trap or a refused fault: which signal it gives, and that one posted. Nothing is lent.
    let trapped: Trapped
    /// A signal that the thread has taken, and that has a handler. Nothing is lent. It changes
    /// the thread's mask by `changeMask`, which passes on what is newly blocked, and uses
    /// `maskBefore` up.
    let deliver: Deliver
    /// For the tests: a thread that ends has emptied its `Caller`, and is still on the list.
    /// Not optional: Swift 6.4.4 crashes on an optional `@convention(thin)` function here.
    let released: Released
    /// The tests' formats start no program.
    let start: Start

    public init(
        systemCall: @escaping SystemCall, trapped: @escaping Trapped, deliver: @escaping Deliver,
        released: @escaping Released, start: @escaping Start = startNothing
    ) {
        self.start = start
        self.systemCall = systemCall
        self.trapped = trapped
        self.deliver = deliver
        self.released = released
    }
}

/// For a contract whose programs are not started from a file.
public let startNothing: ProgramFormat.Start = { _, _, _, _, _, _ throws(Errno) in throw .ENOEXEC }

private let freebsdFormat = Late<ProgramFormat>()
private let testFormat = Late<ProgramFormat>()
/// What a program of FreeBSD's may be given. Not a part of its format: a structure of this
/// size with functions in it stops Swift 6.4.4 in its IR generation.
private let freebsdBounds = Late<ExecveBounds>()

/// Once, at boot, with the format. `EBUSY` for a second time.
public func setExecveBounds(_ bounds: ExecveBounds) throws(Errno) { try freebsdBounds.start(bounds) }

var execveBounds: ExecveBounds { freebsdBounds.value }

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
