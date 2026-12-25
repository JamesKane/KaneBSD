// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals
import Synchronization

// The queue: stock's `sigqueue_*`. All of it is used with the process's lock. A queue that is
// inside the process's state is taken out for that (`ProcessState.withPending`), since its
// records are reached with the state too.

extension PendingSignals {
    /// `kern.sigqueue.max_pending_per_proc`.
    public static var limit: Int { 128 }

    public mutating func addWithoutRecord(_ signal: Signal) {
        set.insert(signal)
        bare.insert(signal)
    }

    /// Newest last. It is on no queue.
    public mutating func add(_ record: consuming Ref<SignalRecord>, _ state: inout ProcessState) {
        let signal = record.object.content.withValue(&state) { content in
            precondition(!content.isQueued, "a signal's record is put on two queues")
            return content.info.signal
        }
        set.insert(signal)
        link(record, &state)
    }

    /// `record`'s own `next` is nil.
    private mutating func link(_ record: consuming Ref<SignalRecord>, _ state: inout ProcessState) {
        record.object.content.withValue(&state) { $0.isQueued = true }
        let tail = record.share()
        var moving: Ref<SignalRecord>? = record
        if let previous = last.take() {
            previous.object.content.withValue(&state) { $0.next = moving.take() }
        } else {
            first = moving.take()
        }
        last = consume tail
        count += 1
    }

    /// Takes off the records that `goes` chooses, and gives each to `gone`. One after the
    /// other, so that no record ends inside another.
    private mutating func unlink(
        _ state: inout ProcessState, _ goes: (borrowing Ref<SignalRecord>, inout SignalRecord.Content) -> Bool,
        _ gone: (consuming Ref<SignalRecord>, inout ProcessState) -> Void
    ) {
        var rest = first.take()
        last = nil
        count = 0
        while let record = rest.take() {
            var isGone = false
            rest = record.object.content.withValue(&state) { content in
                isGone = goes(record, &content)
                if isGone { content.isQueued = false }
                return content.next.take()
            }
            if isGone { gone(record, &state) } else { link(record, &state) }
        }
    }

    /// One instance of `signal`: stock's `sigqueue_get`. One without a record is told first,
    /// and without more than its number.
    public mutating func take(_ signal: Signal, _ state: inout ProcessState) -> (info: SignalInfo, counted: Int)? {
        if !set.contains(signal) { return nil }
        var info: SignalInfo? = nil
        var counted = 0
        var isMore = false
        if bare.contains(signal) {
            bare.remove(signal)
            info = SignalInfo(signal, .none)
        }
        unlink(&state) { _, content in
            if content.info.signal != signal { return false }
            if info != nil {
                isMore = true
                return false
            }
            info = content.info
            if content.isCounted { counted = 1 }
            return true
        } _: { _, _ in }
        if !isMore { set.remove(signal) }
        guard let info else { return nil }
        return (info, counted)
    }

    /// Moves every instance of `signals` to `other`, which is under the same lock.
    public mutating func move(_ signals: SignalSet, to other: inout PendingSignals, _ state: inout ProcessState) {
        if (set & signals).isEmpty { return }
        other.set = other.set | (set & signals)
        other.bare = other.bare | (bare & signals)
        set = set.subtracting(signals)
        bare = bare.subtracting(signals)
        unlink(&state) { _, content in signals.contains(content.info.signal) } _: { record, state in
            other.link(record, &state)
        }
    }

    /// Throws away every instance of `signals`. Returns how many of those records counted.
    public mutating func discard(_ signals: SignalSet, _ state: inout ProcessState) -> Int {
        var thrown = PendingSignals()
        move(signals, to: &thrown, &state)
        return thrown.flush(&state)
    }

    public mutating func flush(_ state: inout ProcessState) -> Int {
        var counted = 0
        unlink(&state) { _, content in
            if content.isCounted { counted += 1 }
            return true
        } _: { _, _ in }
        set = .none
        bare = .none
        return counted
    }

    /// Takes this record off, if it is on this queue.
    public mutating func takeOff(_ wanted: borrowing Ref<SignalRecord>, _ state: inout ProcessState) {
        let address = wanted.address
        var signal: Signal? = nil
        var isMore = false
        unlink(&state) { record, content in
            if record.address != address { return false }
            signal = content.info.signal
            return true
        } _: { _, _ in }
        guard let signal, !bare.contains(signal) else { return }
        var at = first?.share()
        while let record = at.take() {
            at = record.object.content.withValue(&state) { content in
                if content.info.signal == signal { isMore = true }
                return content.next?.share()
            }
        }
        if !isMore { set.remove(signal) }
    }
}
