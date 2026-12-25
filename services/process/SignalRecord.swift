// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals

/// One signal with its `siginfo`, on a queue of pending ones or on none. The lock of the
/// process that it waits for guards it.
public struct SignalRecord: Counted, ~Copyable {
    struct Content: ~Copyable {
        var info: SignalInfo
        /// The queue's own reference to the one after it.
        var next: Ref<SignalRecord>? = nil
        var isQueued = false
    }
    public let references = RefCount()
    let content: GuardedCell<Content, ProcessState>

    /// `process` is the serial of the one it is for.
    public init(_ info: SignalInfo, for process: UInt64) {
        content = GuardedCell(Content(info: info), key: process)
    }

    /// For a child whose parent changes. The record is on no queue, or it would be on the
    /// queue of one process and under the lock of another.
    public borrowing func pass(_ state: inout ProcessState, to process: UInt64) {
        let isQueued = content.withValue(&state) { $0.isQueued }
        precondition(!isQueued, "a signal's record changes its process while it is queued")
        content.pass(&state, to: process)
    }
}
