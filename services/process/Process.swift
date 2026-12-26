// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Synchronization

/// Named without a count, with the tree's lock. Before a process leaves the tree, nobody
/// there names it any more.
public typealias ProcessRef = GuardedRef<Process, ProcessTree>

/// A wait list of one process, for the lock of that same process.
public typealias StateWaitList = GuardedWaitList<ProcessState>

/// A process. Nothing that must sleep to end hangs on its last `Ref`: all that is ended before
/// it is a zombie. References are its threads', the tree's, and those of whoever looks at it.
public struct Process: Numbered, ~Copyable {
    public let references = RefCount()
    public let id: Int32
    /// Ids are used again, and serials are not.
    public let serial: UInt64
    private let stageWord = Atomic<UInt64>(ProcessStage.making.rawValue)
    /// The one word that the hooks of its calls test: not 0 when somebody listens
    /// (docs/lld/syscall-path.md, Hooks for tracing).
    public let tracing = Atomic<UInt64>(tracingOfNewProcesses.load(ordering: .relaxed))
    public let state: SpinLock<ProcessState>
    /// Grows with each change of what the threads keep in their `Caller`.
    let lentGeneration = Atomic<UInt64>(1)
    public let links: GuardedCell<ProcessLinks, ProcessTree>
    /// Who waits for something to happen to a child.
    public let children = GuardedWaitList<ProcessTree>()
    /// The gatherer, until the others are out of the way.
    public let gathered = StateWaitList()
    /// Its threads that are parked or stopped.
    public let resumed = StateWaitList()
    /// The parent of a `vfork`, until this one has given the memory back.
    public let released = StateWaitList()
    /// Its threads in `sigsuspend` and `sigwait`, which only a signal or a time ends.
    public let signalWaits = StateWaitList()
    /// Its threads in `thr_suspend`, until `thr_wake`.
    public let threadWakes = StateWaitList()
    /// The one `SIGCHLD` about it, so that its exit needs no memory. The lock of the process
    /// that is its parent guards what is in it.
    public let childSignal: Ref<SignalRecord>

    private static let lastSerial = Atomic<UInt64>(0)

    /// `state` is asked for with the serial, which is the key of all that its lock guards.
    /// `childSignal` belongs to the parent's lock.
    public init(
        id: Int32, childSignal: consuming Ref<SignalRecord>, links: consuming ProcessLinks,
        state: (UInt64) throws(Errno) -> ProcessState
    ) throws(Errno) {
        // Relaxed: only that no two are the same matters.
        let serial = Self.lastSerial.wrappingAdd(1, ordering: .relaxed).newValue
        let made = try state(serial)
        precondition(made.cellKey == serial, "a process gets the state of another")
        self.id = id
        self.serial = serial
        self.state = SpinLock(made, rank: .process)
        self.links = GuardedCell(links, key: ProcessTree.key)
        self.childSignal = childSignal
    }

    /// Right for as long as the caller holds the tree's lock or the process's. Without either
    /// it may be over at once.
    // Acquiring: pairs with `advance`, for whoever looks without a lock.
    public var stage: ProcessStage { ProcessStage(rawValue: stageWord.load(ordering: .acquiring))! }

    /// With both locks, so either is enough to read it.
    public borrowing func advance(to next: ProcessStage, _ tree: inout ProcessTree, _ state: inout ProcessState) {
        precondition(state.cellKey == serial, "a process's stage is changed with another's lock")
        // Relaxed: the locks order it.
        let now = stageWord.load(ordering: .relaxed)
        precondition(next.rawValue == now + 1, "a process's stage goes backwards, or leaves one out")
        stageWord.store(next.rawValue, ordering: .releasing)
    }
}
