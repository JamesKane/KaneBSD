// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals

// The plain values of the tree (docs/lld/process-lifecycle.md, The parts). The steps in
// TreeSteps.swift, GroupSteps.swift and WaitSteps.swift are written against them, so that the
// host's tests and the model checker run the kernel's own code.

/// How far a process is in its life. It only goes forward. Being stopped or traced stands
/// beside it.
public enum ProcessStage: UInt64, Sendable {
    /// Only the thread that forks knows it.
    case making
    case alive
    /// One thread is left, which takes it apart.
    case exiting
    /// Only its status is left.
    case zombie
    /// Collected.
    case gone
}

/// How a process ended.
public enum ExitStatus: Equatable, BitwiseCopyable, Sendable {
    case exited(Int32)
    case killed(Signal, hasCore: Bool)

    /// The status that `wait` gives: stock's `KW_EXITCODE`.
    public var waitStatus: Int32 {
        switch self {
        case .exited(let value): (value & 0xff) << 8
        case .killed(let signal, let hasCore): signal.rawValue | (hasCore ? 0x80 : 0)
        }
    }
    /// `si_code` and `si_status` of the `SIGCHLD` about it.
    public var code: SignalInfo.Code {
        switch self {
        case .exited: .exited
        case .killed(_, let hasCore): hasCore ? .dumped : .killed
        }
    }
    public var value: Int32 {
        switch self {
        case .exited(let value): value
        case .killed(let signal, _): signal.rawValue
        }
    }
}

/// What a process has used, or its collected children: the values of `struct rusage`.
public struct ResourceUsage: Equatable, BitwiseCopyable, Sendable {
    /// In nanoseconds.
    public var userTime: UInt64 = 0, systemTime: UInt64 = 0
    /// In KiB, the most at one time.
    public var residentSet: UInt64 = 0
    public var faultsWithoutRead: UInt64 = 0, faultsWithRead: UInt64 = 0
    public var blocksRead: UInt64 = 0, blocksWritten: UInt64 = 0
    public var messagesSent: UInt64 = 0, messagesReceived: UInt64 = 0
    public var signals: UInt64 = 0
    public var switchesByWaiting: UInt64 = 0, switchesByOthers: UInt64 = 0
    public init() {}

    /// Stock's `ruadd`: the largest resident set, and the sum of the rest.
    public mutating func add(_ other: ResourceUsage) {
        userTime &+= other.userTime
        systemTime &+= other.systemTime
        residentSet = max(residentSet, other.residentSet)
        faultsWithoutRead &+= other.faultsWithoutRead
        faultsWithRead &+= other.faultsWithRead
        blocksRead &+= other.blocksRead
        blocksWritten &+= other.blocksWritten
        messagesSent &+= other.messagesSent
        messagesReceived &+= other.messagesReceived
        signals &+= other.signals
        switchesByWaiting &+= other.switchesByWaiting
        switchesByOthers &+= other.switchesByOthers
    }
}

/// All that is left of a zombie.
public struct Ended: BitwiseCopyable, Sendable {
    public var status: ExitStatus
    public var own: ResourceUsage
    public var children: ResourceUsage
    public init(status: ExitStatus, own: ResourceUsage, children: ResourceUsage) {
        self.status = status
        self.own = own
        self.children = children
    }
}

/// Who may still collect it. It leaves the tree when the last is used.
public struct Claims: BitFlags {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static var parent: Claims { Claims(rawValue: 1) }
    public static var descriptor: Claims { Claims(rawValue: 2) }
}

/// A process's relations, all of them names without a count. The tree's lock guards them.
public struct TreeLinks<Member: BitwiseCopyable, GroupName: BitwiseCopyable>: BitwiseCopyable {
    /// Who may wait for it: its debugger, while it has one. Nil only for process 0.
    public var parent: Member? = nil
    public var realParent: Member? = nil
    public var firstChild: Member? = nil, nextSibling: Member? = nil, previousSibling: Member? = nil
    /// Who traces it. Nil from its exit on, as stock clears `P_TRACED`.
    public var debugger: Member? = nil
    /// Children that others debug, and this one's place among those of `orphanOf`.
    public var firstOrphan: Member? = nil, nextOrphan: Member? = nil, previousOrphan: Member? = nil
    public var orphanOf: Member? = nil
    /// Who gets the children that it leaves. Process 0 is its own.
    public var reaper: Member? = nil
    /// Those whose `reaper` it is: stock's `p_reaplist`.
    public var firstReapee: Member? = nil, nextReapee: Member? = nil, previousReapee: Member? = nil
    public var isReaper = false
    /// Stock's `p_reapsubtree`: its number is not given out while anybody has it.
    public var subtree: Int32 = 0
    public var nextMember: Member? = nil, previousMember: Member? = nil
    /// Stock's `jobc_parent`: the real parent, or for one that has exited the reaper that
    /// stands in. Nil from its own exit on.
    public var jobParent: Member? = nil
    public var firstJobChild: Member? = nil, nextJobChild: Member? = nil, previousJobChild: Member? = nil
    /// It is one of its group's `parentsOutside`.
    public var countsOutside = false
    /// Exit has taken it out of job control: stock's `P_TREE_GRPEXITED`.
    public var hasExited = false
    /// The chain of the id table.
    public var nextWithId: Member? = nil

    public init() {}
}

/// A process group's part.
public struct GroupLinks<Member: BitwiseCopyable, GroupName: BitwiseCopyable>: BitwiseCopyable {
    public var firstMember: Member? = nil
    public var count = 0
    /// Members whose parent is in another group of the same session.
    public var parentsOutside = 0
    /// A terminal does not stop it: stock's `PGRP_ORPHANED`, which is set when the last such
    /// parent goes, and not for a group that never had one.
    public var isOrphaned = false
    public var nextWithId: GroupName? = nil
    public init() {}
}

/// A session's part.
public struct SessionLinks<Member: BitwiseCopyable>: BitwiseCopyable {
    /// Nil once it has exited.
    public var leader: Member? = nil
    public var groups = 0
    public init() {}
}

/// `wait6`'s options.
public struct WaitOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var noHang: WaitOptions { WaitOptions(rawValue: 1) }
    /// `WUNTRACED`, or `WSTOPPED`.
    public static var stopped: WaitOptions { WaitOptions(rawValue: 2) }
    public static var continued: WaitOptions { WaitOptions(rawValue: 4) }
    public static var noWait: WaitOptions { WaitOptions(rawValue: 8) }
    public static var exited: WaitOptions { WaitOptions(rawValue: 16) }
    public static var trapped: WaitOptions { WaitOptions(rawValue: 32) }
    public static var linuxClone: WaitOptions { WaitOptions(rawValue: 0x8000_0000) }
    static var all: WaitOptions {
        WaitOptions(rawValue: 0x3f | WaitOptions.linuxClone.rawValue)
    }
}

/// Which children `wait6` means: stock's `idtype_t` and `id_t`. A kind that is not here
/// matches no child.
public struct WaitSelection: BitwiseCopyable, Sendable {
    public var kind: Int32
    public var id: Int64
    public init(kind: Int32, id: Int64) {
        self.kind = kind
        self.id = id
    }
    public static var processKind: Int32 { 0 }
    public static var groupKind: Int32 { 2 }
    public static var sessionKind: Int32 { 3 }
    public static var userKind: Int32 { 5 }
    public static var groupIdKind: Int32 { 6 }
    public static var allKind: Int32 { 7 }
    public static var jailKind: Int32 { 12 }

    /// What `wait4`'s `pid` says: stock's `kern_wait`. It adds `WEXITED` and `WTRAPPED`.
    public static func ofWait4(_ pid: Int32) -> WaitSelection {
        if pid == -1 { return WaitSelection(kind: allKind, id: 0) }
        if pid < 0 { return WaitSelection(kind: groupKind, id: Int64(UInt32(bitPattern: 0 &- pid))) }
        return WaitSelection(kind: processKind, id: Int64(pid))
    }
}

/// What `wait` found out about a child.
public struct ChildReport: BitwiseCopyable, Sendable {
    public var process: Int32 = 0
    /// Its effective user.
    public var user: UInt32 = 0
    /// `si_code` and `si_status`.
    public var code = SignalInfo.Code.none
    public var value: Int32 = 0
    /// The `int` of `wait4`.
    public var status: Int32 = 0
    /// Its own usage, which for a zombie has its children's in it, and its children's.
    public var own = ResourceUsage()
    public var children = ResourceUsage()
    public init() {}
}
