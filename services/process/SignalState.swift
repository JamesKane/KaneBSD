// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals

/// Signals that wait to be taken, of a process or of one thread.
public struct PendingSignals: ~Copyable {
    /// Also those without a record, for which there was no memory.
    public var set = SignalSet.none
    /// Those that are pending without a record.
    var bare = SignalSet.none
    /// Oldest first.
    var first, last: Ref<SignalRecord>?
    public internal(set) var count = 0
    public init() {}

    /// The lock is needed to reach a record's link, so whoever ends a queue empties it first.
    /// Else its records would end one inside another, for each as long as the queue.
    deinit {
        if first != nil { panic("a queue of signals ends with records on it") }
    }
}

/// What a process does with signals, and those that are pending for it as a whole.
public struct SignalState: ~Copyable {
    public var actions: SignalActions
    public var pending = PendingSignals()
    /// Records that were made for this process's queues and are on one: stock's
    /// `p_pendingcnt`.
    public internal(set) var queuedRecords = 0
    public init(_ actions: consuming SignalActions) { self.actions = actions }
}

/// `sigaltstack`.
public struct AlternateStack: BitwiseCopyable, Sendable {
    public var address: UInt64
    public var size: UInt64
    public init(address: UInt64, size: UInt64) {
        self.address = address
        self.size = size
    }
}

/// One thread's part.
public struct ThreadSignals: ~Copyable {
    public var mask: SignalSet
    /// The mask to put back on the way to the program: `sigsuspend` and its like. A delivery
    /// uses it up.
    public var maskBefore: SignalSet? = nil
    /// Sent to this thread, as faults are.
    public var pending = PendingSignals()
    /// Nil: none, or not enabled.
    public var alternateStack: AlternateStack? = nil
    public init(mask: SignalSet) { self.mask = mask.asMask }

    /// What `fork` copies for the child's thread: the mask and the alternate stack, and
    /// nothing that is pending.
    public borrowing func child() -> ThreadSignals {
        var child = ThreadSignals(mask: mask)
        child.alternateStack = alternateStack
        return child
    }
}
