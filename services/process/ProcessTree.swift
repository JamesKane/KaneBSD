// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals
import Synchronization

/// What the one lock of the tree guards: which processes, groups and sessions there are, and
/// through `inout` to it the links of each.
public struct ProcessTree: CellGuard, ~Copyable {
    /// There is one tree, so all its cells have the same key.
    static var key: UInt64 { 0 }
    public var cellKey: UInt64 { Self.key }
    private static let isMade = Atomic<Bool>(false)

    /// All processes, newest first, zombies too. With `ProcessLinks.nextInTree` these are the
    /// tree's own references.
    public var first: Ref<Process>? = nil
    public var count = 0

    /// `EBUSY` for a second one: a cell must not have two locks.
    public init() throws(Errno) {
        // Relaxed: it only counts.
        guard Self.isMade.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { throw .EBUSY }
    }
}

public let processTree = Late<SpinLock<ProcessTree>>()

/// Makes the tree, at boot.
public func startProcessTree() throws(Errno) {
    try processTree.start(SpinLock(ProcessTree(), rank: .processTree))
}

/// How a process ended.
public enum ExitStatus: Equatable, BitwiseCopyable, Sendable {
    case exited(Int32)
    case killed(Signal, hasCore: Bool)
}

/// What a process has used, or its collected children: the values of `struct rusage`.
public struct ResourceUsage: BitwiseCopyable, Sendable {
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

/// A process's place among the others.
public struct ProcessLinks: ~Copyable {
    /// Who may wait for it: its debugger, while it has one. Nil only for process 0.
    public var parent: ProcessRef?
    public var realParent: ProcessRef?
    public var firstChild, nextSibling, previousSibling: ProcessRef?
    public var debugger: ProcessRef?
    /// Children that others debug, and this one's place among its real parent's.
    public var firstOrphan, nextOrphan: ProcessRef?
    /// Who gets the children that it leaves.
    public var reaper: ProcessRef?
    /// Nil once it is collected.
    public var group: Ref<ProcessGroup>?
    public var nextMember, previousMember: ProcessRef?
    public var nextInTree: Ref<Process>? = nil
    /// From *zombie* on.
    public var ended: Ended? = nil
    public var childrensUsage = ResourceUsage()
    public var claims = Claims.parent

    public init(parent: ProcessRef?, reaper: ProcessRef?, group: consuming Ref<ProcessGroup>?) {
        self.parent = parent
        realParent = parent
        self.reaper = reaper
        self.group = group
    }
}

/// A process group. Its members' references keep the memory.
public struct ProcessGroup: Counted, ~Copyable {
    public struct Links: ~Copyable {
        public var firstMember: ProcessRef? = nil
        public var count = 0
        /// Members whose parent is in another group of the same session. At 0 the group is
        /// orphaned, and a terminal does not stop it.
        public var parentsOutside = 0
    }
    public let references = RefCount()
    public let id: Int32
    public let session: Ref<Session>
    public let links = GuardedCell<Links, ProcessTree>(Links(), key: ProcessTree.key)
    public init(id: Int32, session: consuming Ref<Session>) {
        self.id = id
        self.session = session
    }
}

/// A session. Its terminal comes with the terminals.
public struct Session: Counted, ~Copyable {
    public struct Links: ~Copyable {
        /// Nil once it has exited.
        public var leader: ProcessRef? = nil
        public var groups = 0
        /// `setlogin`'s: at most 32 bytes, and zeros.
        public var login = InlineArray<33, UInt8>(repeating: 0)
    }
    public let references = RefCount()
    public let id: Int32
    public let links = GuardedCell<Links, ProcessTree>(Links(), key: ProcessTree.key)
    public init(id: Int32) { self.id = id }
}
