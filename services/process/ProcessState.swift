// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Vfs

/// One thread needs the others out of the way.
public struct Gathering: BitwiseCopyable, Sendable {
    public enum Kind: Equatable, BitwiseCopyable, Sendable {
        /// They park on their way back to the program, for `fork` and the start of `execve`.
        case boundary
        /// They end, for exit and the commit of `execve`.
        case end
    }
    /// The serial of the thread that gathers.
    public let gatherer: UInt64
    public var kind: Kind
    public init(gatherer: UInt64, kind: Kind) {
        self.gatherer = gatherer
        self.kind = kind
    }
}

public struct Stop: BitwiseCopyable, Sendable {
    /// Who stopped it.
    public let signal: Signal
    /// Each stop is told once, when all its threads count as stopped.
    public var isParentTold = false
    /// `wait` has reported it: stock's `P_WAITED`.
    public var isWaited = false
    public init(_ signal: Signal) { self.signal = signal }
}

/// The threads of a process, newest first, linked through `ThreadShare.next`.
public struct ThreadList: ~Copyable {
    public var first: Ref<ProgramThread>? = nil
    public var count = 0
    public init() {}
}

/// What it runs.
public struct Image: ~Copyable {
    /// `p_comm`: at most 19 bytes, and zeros.
    public var name = InlineArray<20, UInt8>(repeating: 0)
    /// The arguments as `ps` shows them, each with its zero. Nil when they were too long.
    public var arguments: Table<UInt8>? = nil
    public var text: Use<Vnode>? = nil
    public init() {}
}

/// A process's own affairs, under its lock.
public struct ProcessState: CellGuard, ~Copyable {
    /// The process's serial.
    public let cellKey: UInt64
    public var threads = ThreadList()
    public var gathering: Gathering? = nil
    public var stopped: Stop? = nil
    /// It went on after a complete stop, and `wait` has not collected that.
    public var isContinued = false
    /// These are nil from the exit on.
    public var space: Use<AddressSpace>?
    public var files: Use<DescriptorTable>?
    public var directories: Use<Directories>?
    public var limits: Ref<Limits>?
    /// The memory is its parent's, who waits for it on `released`: `vfork`.
    public var isBorrowing = false
    public var credential: Ref<Credential>
    /// Its identities have changed since `execve`: stock's `P_SUGID`.
    public var hasChangedIdentity = false
    /// It has called `execve`, so its parent cannot move it to another group: stock's `P_EXEC`.
    public var hasExecuted = false
    public var signals: SignalState
    /// How many signals to its group it has been sent. Fork compares it.
    public var groupSignals: UInt64 = 0
    public var image = Image()

    public init(
        serial: UInt64, space: consuming Use<AddressSpace>?, files: consuming Use<DescriptorTable>,
        directories: consuming Use<Directories>, limits: consuming Ref<Limits>, credential: consuming Ref<Credential>,
        signals: consuming SignalState
    ) {
        cellKey = serial
        self.space = space
        self.files = consume files
        self.directories = consume directories
        self.limits = consume limits
        self.credential = credential
        self.signals = signals
    }
}
