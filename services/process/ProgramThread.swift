// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals
import Synchronization

/// What a thread leaves for its way back, where all endings happen.
public enum EndingNote: Equatable, BitwiseCopyable, Sendable {
    /// `thr_exit`.
    case thread
    /// `_exit`, or a signal that kills.
    case process(ExitStatus)
}

/// The side of a thread that its process's lock guards.
public struct ThreadShare: ~Copyable {
    /// The list's own reference to the next one.
    public var next: Ref<ProgramThread>? = nil
    /// It waits at the boundary or in `vfork`, and touches nothing of the process until it has
    /// looked again under this lock. It counts as stopped.
    public var isParked = false
    /// It stopped inside a wait.
    public var isStopped = false
    /// It is on its way out: `thr_exit` marks itself, a gathering the others.
    public var isEnding = false
    public var note: EndingNote? = nil
    public var signals: ThreadSignals
    init(signals: consuming ThreadSignals) { self.signals = signals }
}

/// The program's side of a thread. `Programs` keeps it for the running thread.
public struct ProgramThread: Numbered, ~Copyable {
    public let references = RefCount()
    /// `td_tid`.
    public let id: Int32
    public let serial: UInt64
    public let process: Ref<Process>
    /// Where its `Thread` is, for whoever holds the process's lock while it is on the list.
    /// 0 until it is made.
    let thread = Atomic<UInt64>(0)
    public let share: GuardedCell<ThreadShare, ProcessState>

    private static let lastSerial = Atomic<UInt64>(0)

    /// Before the thread is on the list, so that whoever posts a signal reaches it.
    public borrowing func runs(as thread: ThreadRef) {
        // Releasing: pairs with the load of whoever asks it to look.
        self.thread.store(thread.rawValue, ordering: .releasing)
    }

    public init(id: Int32, of process: consuming Ref<Process>, mask: SignalSet) {
        self.id = id
        // Relaxed: only that no two are the same matters.
        serial = Self.lastSerial.wrappingAdd(1, ordering: .relaxed).newValue
        share = GuardedCell(ThreadShare(signals: ThreadSignals(mask: mask)), key: process.object.serial)
        self.process = process
    }
}
