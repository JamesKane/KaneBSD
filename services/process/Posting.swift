// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Synchronization

// The kernel's form of SignalSteps.swift: a process's state is what the steps post to, and
// the tree is what they tell parents through.

/// A thread of a process, for as long as its lock is held.
public typealias ListedThread = GuardedRef<ProgramThread, ProcessState>

extension ProcessState {
    public mutating func name(of thread: borrowing Ref<ProgramThread>) -> ListedThread { ListedThread(thread, &self) }

    /// Lends a queue beside the state, of one thread or with nil of the process.
    public mutating func withPending<R>(
        of name: ListedThread?, _ body: (inout PendingSignals, inout ProcessState) -> R
    ) -> R {
        var queue = PendingSignals()
        swapPending(name, &queue)
        let result = body(&queue, &self)
        swapPending(name, &queue)
        return result
    }

    private mutating func swapPending(_ name: ListedThread?, _ queue: inout PendingSignals) {
        var other = exchange(&queue, with: PendingSignals())
        if let name {
            name.withObject(&self) { thread, state in
                thread.share.withValue(&state) { other = exchange(&$0.signals.pending, with: other) }
            }
        } else {
            other = exchange(&signals.pending, with: other)
        }
        queue = other
    }

    /// Makes `info` pending. Stock's `sigqueue_add`: `SIGKILL` and `SIGSTOP` have no record,
    /// and another signal has none when there is no memory or the process has too many. With
    /// `mustQueue`, as `sigqueue`, that is `EAGAIN` instead. No allocation waits.
    public mutating func queue(_ info: SignalInfo, for name: ListedThread?, mustQueue: Bool) throws(Errno) {
        let signal = info.signal
        var isRefused = false
        withPending(of: name) { queue, state in
            var isQueued = false
            if signal != .kill && signal != .stop {
                if state.signals.queuedRecords < PendingSignals.limit,
                   let record = Ref(SignalRecord(info, for: state.cellKey, isCounted: true)) {
                    queue.add(record, &state)
                    state.signals.queuedRecords += 1
                    isQueued = true
                }
                isRefused = !isQueued && mustQueue
            }
            if !isQueued && !isRefused { queue.addWithoutRecord(signal) }
        }
        if isRefused { throw .EAGAIN }
    }

    /// Throws away all that is pending, of the process and of its threads: a process that
    /// begins to exit, with the records of its children's `SIGCHLD`.
    public mutating func flushSignals() { throwAwayEverywhere(.all) }
}

extension ProcessState: SignalTarget {
    public mutating func firstThread() -> ListedThread? {
        guard let first = threads.first?.share() else { return nil }
        return ListedThread(first, &self)
    }

    public mutating func thread(after name: ListedThread) -> ListedThread? {
        let next = name.withObject(&self) { thread, state in
            thread.share.withValue(&state) { $0.next?.share() }
        }
        guard let next else { return nil }
        return ListedThread(next, &self)
    }

    public mutating func standing(of name: ListedThread) -> ThreadStanding {
        name.withObject(&self) { thread, state in
            thread.share.withValue(&state) {
                var its = ThreadStanding(serial: thread.serial, number: thread.id, mask: $0.signals.mask,
                                         isParked: $0.isParked, isStopped: $0.isStopped, isEnding: $0.isEnding)
                its.alsoBlocked = $0.signals.fastBlock.blocked
                return its
            }
        }
    }

    public mutating func storeMask(_ mask: SignalSet, of name: ListedThread) {
        name.withObject(&self) { thread, state in
            thread.share.withValue(&state) { $0.signals.mask = mask }
        }
    }

    public mutating func storeParked(_ isParked: Bool, of name: ListedThread) {
        name.withObject(&self) { thread, state in
            thread.share.withValue(&state) { $0.isParked = isParked }
        }
    }

    public mutating func ask(_ name: ListedThread, _ bits: Attention, _ spinning: inout Spinning) {
        // Acquiring: pairs with `runs`.
        let thread = name.withObject(&self) { thread, _ in thread.thread.load(ordering: .acquiring) }
        if thread != 0 { postAttention(bits, to: ThreadRef(thread), &spinning) }
    }

    public mutating func action(of signal: Signal) -> SignalAction { signals.actions[signal] }

    public mutating func pending(of name: ListedThread?) -> SignalSet {
        guard let name else { return signals.pending.set }
        return name.withObject(&self) { thread, state in
            thread.share.withValue(&state) { $0.signals.pending.set }
        }
    }

    public mutating func throwAway(_ thrown: SignalSet, of name: ListedThread?) {
        withPending(of: name) { queue, state in state.signals.queuedRecords -= queue.discard(thrown, &state) }
    }

    public mutating func dequeue(_ signal: Signal, of name: ListedThread?) -> SignalInfo? {
        withPending(of: name) { queue, state in
            guard let taken = queue.take(signal, &state) else { return nil }
            state.signals.queuedRecords -= taken.counted
            return taken.info
        }
    }

    public var isStopped: Bool { stopped != nil }
    public var realUser: UInt32 { credential.object.realUser }

    public mutating func stop(by signal: Signal) { stopped = Stop(signal) }
    public mutating func clearStop() { stopped = nil }

    public mutating func takeUntoldStop() -> Signal? {
        guard let stop = stopped, !stop.isParentTold else { return nil }
        stopped?.isParentTold = true
        return stop.signal
    }

    public mutating func noteContinued() { isContinued = true }

    public mutating func takeContinued() -> Bool {
        let was = isContinued
        isContinued = false
        return was
    }
}

extension ProcessTree: SignalFamily {
    public mutating func parent(of member: ProcessRef) -> ProcessRef? {
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { $0.parent } }
    }

    public mutating func number(of member: ProcessRef) -> Int32 {
        member.withObject(&self) { process, _ in process.id }
    }

    public mutating func outside(_ member: ProcessRef) -> SignalCondition {
        member.withObject(&self) { process, tree in
            var condition = SignalCondition.none
            if process.id <= 1 { condition = condition | .system }
            switch process.stage {
            case .making, .alive: break
            case .exiting, .zombie, .gone: condition = condition | .exiting
            }
            if let group = process.links.withValue(&tree, { $0.group?.share() }),
               group.object.links.withValue(&tree, { $0.isOrphaned }) {
                condition = condition | .orphaned
            }
            return condition
        }
    }

    public mutating func withSignals<R>(
        of member: ProcessRef, _ spinning: inout Spinning,
        _ body: (inout ProcessTree, inout ProcessState, inout Spinning) -> R
    ) -> R {
        member.withObject(&self) { process, tree in
            process.state.withLock(&spinning) { state, inner in body(&tree, &state, &inner) }
        }
    }

    public mutating func wakeWaiters(of member: ProcessRef, _ spinning: inout Spinning) {
        member.withObject(&self) { process, tree in process.children.wakeAll(&tree, &spinning) }
    }

    public mutating func wakeStopped(of member: ProcessRef, _ target: inout ProcessState, _ spinning: inout Spinning) {
        member.withObject(&self) { process, _ in process.resumed.wakeAll(&target, &spinning) }
    }

    private mutating func record(of child: ProcessRef) -> Ref<SignalRecord> {
        child.withObject(&self) { process, _ in process.childSignal.share() }
    }

    public mutating func isRecordQueued(_ child: ProcessRef, _ parent: inout ProcessState) -> Bool {
        record(of: child).object.content.withValue(&parent) { $0.isQueued }
    }

    public mutating func writeRecord(_ child: ProcessRef, _ parent: inout ProcessState, _ info: SignalInfo) {
        record(of: child).object.content.withValue(&parent) { $0.info = info }
    }

    public mutating func queueRecord(_ child: ProcessRef, _ parent: inout ProcessState) {
        var record: Ref<SignalRecord>? = record(of: child)
        parent.withPending(of: nil) { queue, state in
            if let record = record.take() { queue.add(record, &state) }
        }
    }

    public mutating func unqueueRecord(_ child: ProcessRef, _ parent: inout ProcessState) {
        let record = record(of: child)
        parent.withPending(of: nil) { queue, state in queue.takeOff(record, &state) }
    }

    public mutating func handRecord(_ child: ProcessRef, _ parent: inout ProcessState, to next: ProcessRef) {
        record(of: child).object.pass(&parent, to: next.serial)
    }

    /// Sends a signal to a process, or to its thread with the id `thread`, as `kill`, `thr_kill` and the
    /// kernel do. Permission is the caller's affair. `current` is the serial of the running
    /// thread, which a signal of a process to itself goes to; else 0. `toGroup` counts it in
    /// `groupSignals`. `ESRCH` for a thread that it does not have, `EAGAIN` only with
    /// `mustQueue`.
    public mutating func postSignal(
        _ info: SignalInfo, to member: ProcessRef, thread: Int32? = nil, current: UInt64 = 0,
        toGroup: Bool = false, mustQueue: Bool = false, _ spinning: inout Spinning
    ) throws(Errno) {
        var refusal: Errno? = nil
        let result = deliverPost(info.signal, to: member, thread: thread, current: current, &spinning) { state, name in
            do throws(Errno) {
                try state.queue(info, for: name, mustQueue: mustQueue)
            } catch {
                refusal = error
            }
        }
        if result.isThreadMissing { throw .ESRCH }
        // After it is pending: fork notes the count and then looks for signals.
        if toGroup { countGroupSignal(member, &spinning) }
        if let refusal { throw refusal }
    }
}
