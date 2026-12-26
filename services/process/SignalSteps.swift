// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// What races when a signal is posted, taken and passed on, and when a child tells its
// parent (docs/lld/process-lifecycle.md, Signals). Written against what the locks guard, so
// that the model checker runs these steps. The kernel's forms are in Posting.swift.

/// What the steps ask about one thread of a process.
public struct ThreadStanding: BitwiseCopyable, Sendable {
    public var serial: UInt64
    /// `td_tid`.
    public var number: Int32
    public var mask: SignalSet
    public var isParked, isStopped, isEnding: Bool
    /// What its `sigfastblock` holds back beside the mask.
    public var alsoBlocked = SignalSet.none
    public init(
        serial: UInt64, number: Int32, mask: SignalSet, isParked: Bool = false, isStopped: Bool = false,
        isEnding: Bool = false
    ) {
        self.serial = serial
        self.number = number
        self.mask = mask
        self.isParked = isParked
        self.isStopped = isStopped
        self.isEnding = isEnding
    }
}

/// What came of a post, for whoever also has the tree's lock.
public struct PostResult: BitwiseCopyable, Sendable {
    /// A stopped process goes on, and every thread of it had stopped.
    public var wasHalted = false
    public var resumed = false
    /// A stop: a continue that the parent has not collected is not told any more.
    public var withdrawsContinue = false
    /// No thread was there to take a stop, so the sender has.
    public var stopped = false
    /// It was for a thread that the process does not have: `ESRCH`. Nothing is done.
    public var isThreadMissing = false
}

/// A signal that a thread has taken.
public struct TakenSignal: BitwiseCopyable, Sendable {
    public var taking: Taking
    public var info: SignalInfo
    /// The action as it was when it was taken: what a delivery enters.
    public var action: SignalAction
}

/// A process's threads and signals: what its lock guards.
public protocol SignalTarget: ~Copyable {
    /// A thread of it, for as long as the lock is held.
    associatedtype ListedThread

    mutating func firstThread() -> ListedThread?
    mutating func thread(after name: ListedThread) -> ListedThread?
    mutating func standing(of name: ListedThread) -> ThreadStanding
    mutating func storeMask(_ mask: SignalSet, of name: ListedThread)
    /// The mark that it waits and touches nothing of the process.
    mutating func storeParked(_ isParked: Bool, of name: ListedThread)
    /// Sets bits in its `attention`, and ends its wait if one of them may.
    mutating func ask(_ name: ListedThread, _ bits: Attention, _ spinning: inout Spinning)

    mutating func action(of signal: Signal) -> SignalAction
    /// Of one thread, or with nil of the process as a whole.
    mutating func pending(of name: ListedThread?) -> SignalSet
    mutating func throwAway(_ signals: SignalSet, of name: ListedThread?)
    /// Takes one instance off. Nil: none is pending there.
    mutating func dequeue(_ signal: Signal, of name: ListedThread?) -> SignalInfo?

    var isStopped: Bool { get }
    var isBorrowing: Bool { get }
    var realUser: UInt32 { get }
    mutating func stop(by signal: Signal)
    mutating func clearStop()
    /// The signal of a stop that the parent has not been told of, and notes that it now is.
    mutating func takeUntoldStop() -> Signal?
    mutating func noteContinued()
    /// Whether it went on and that was not collected. It is not told any more.
    mutating func takeContinued() -> Bool

    /// A requirement, so that a model can plant a bug in it. The default is `passOnToAnother`.
    mutating func passOn(_ signals: SignalSet, _ spinning: inout Spinning)
    /// The same. The default is `settleStopForParked`.
    mutating func settleStop(_ outside: SignalCondition) -> Bool
}

extension SignalTarget where Self: ~Copyable {
    mutating func condition(_ outside: SignalCondition) -> SignalCondition {
        var condition = outside
        if isStopped { condition = condition | .stopped }
        if isBorrowing { condition = condition | .borrowing }
        return condition
    }

    /// Stock's `sigtd`: the running thread if it can, else one that does not block it, rather
    /// one that looks soon than one that is parked. Nil: all block it.
    mutating func threadFor(_ signal: Signal, current: UInt64) -> ListedThread? {
        var at = firstThread()
        var looks: ListedThread? = nil, parked: ListedThread? = nil
        while let name = at {
            let its = standing(of: name)
            if !its.isEnding && !its.mask.contains(signal) {
                if its.serial == current && !its.isParked { return name }
                if its.isParked { parked = name } else if looks == nil { looks = name }
            }
            at = thread(after: name)
        }
        return looks ?? parked
    }

    public mutating func threadNumbered(_ number: Int32) -> ListedThread? {
        var at = firstThread()
        while let name = at {
            if standing(of: name).number == number { return name }
            at = thread(after: name)
        }
        return nil
    }

    /// Every thread is parked or stopped. Without `countingEnding`, those on their way out do
    /// not matter.
    mutating func isHalted(countingEnding: Bool) -> Bool {
        var at = firstThread()
        while let name = at {
            let its = standing(of: name)
            if !its.isParked && !its.isStopped && (countingEnding || !its.isEnding) { return false }
            at = thread(after: name)
        }
        return true
    }

    /// Of the process and of all its threads.
    public mutating func throwAwayEverywhere(_ signals: SignalSet) {
        if signals.isEmpty { return }
        throwAway(signals, of: nil)
        var at = firstThread()
        while let name = at {
            throwAway(signals, of: name)
            at = thread(after: name)
        }
    }

    /// Stock's `tdsendsignal`. `thread` is nil for a signal to the process. `enqueue` makes
    /// it pending, where it belongs. `current` is the serial of the running thread, or 0.
    public mutating func post<E: Error>(
        _ signal: Signal, to thread: ListedThread?, current: UInt64, _ outside: SignalCondition,
        _ spinning: inout Spinning, _ enqueue: (inout Self, ListedThread?) throws(E) -> Void
    ) throws(E) -> PostResult {
        let condition = condition(outside)
        let chosen = thread ?? threadFor(signal, current: current)
        var isBlocked = true
        if let chosen { isBlocked = standing(of: chosen).mask.contains(signal) }
        let posted = posting(signal, action(of: signal), isBlocked: isBlocked, condition)
        var result = PostResult()
        throwAwayEverywhere(posted.removes)
        result.withdrawsContinue = posted.removes == SignalSet(.resume)
        if posted.keeps { try enqueue(&self, thread) }
        if posted.resumes {
            result.resumed = true
            result.wasHalted = isHalted(countingEnding: true)
            clearStop()
        }
        if posted.notifies, let chosen { ask(chosen, .signal, &spinning) }
        if posted.keeps && signal.defaultAction == .stop { result.stopped = settleStop(outside) }
        return result
    }

    /// A stop that no thread is there to take, because all are parked, as when a shell's child
    /// waits in `vfork`: it is done for them. After a post, and after a thread has parked or
    /// begun to end. True if the process is stopped by it.
    public mutating func settleStop(_ outside: SignalCondition) -> Bool { settleStopForParked(outside) }

    public mutating func settleStopForParked(_ outside: SignalCondition) -> Bool {
        let condition = condition(outside)
        if condition.contains(.stopped) || !isHalted(countingEnding: false) { return false }
        var at: ListedThread? = firstThread()
        var isProcess = true
        // The process's queue first, and then each thread's.
        while isProcess || at != nil {
            let name = isProcess ? nil : at
            var left = pending(of: name)
            if left.contains(.kill) { return false }
            left = left & .stops
            while let signal = left.first {
                left.remove(signal)
                if taking(signal, action(of: signal), condition) != .stop { continue }
                if let name {
                    let its = standing(of: name)
                    if its.isEnding || its.mask.contains(signal) { continue }
                } else if threadFor(signal, current: 0) == nil {
                    continue
                }
                throwAwayEverywhere(SignalSet(signal))
                stop(by: signal)
                return true
            }
            if isProcess {
                isProcess = false
            } else if let name {
                at = thread(after: name)
            }
        }
        return false
    }

    /// Stock's `reschedule_signals`: whoever no longer takes what is pending for the process
    /// sends another thread to look, under the same hold of the lock. Else it is stranded.
    public mutating func passOn(_ signals: SignalSet, _ spinning: inout Spinning) {
        passOnToAnother(signals, &spinning)
    }

    public mutating func passOnToAnother(_ signals: SignalSet, _ spinning: inout Spinning) {
        var left = pending(of: nil) & signals
        while let signal = left.first {
            left.remove(signal)
            if let other = threadFor(signal, current: 0) { ask(other, .signal, &spinning) }
        }
    }

    /// Sets *signal* for a thread if something is pending that it does not block: after its
    /// mask has changed, and after `execve`.
    public mutating func lookAgain(_ name: ListedThread, _ spinning: inout Spinning) {
        let mask = standing(of: name).mask
        if !(pending(of: name) | pending(of: nil)).subtracting(mask).isEmpty { ask(name, .signal, &spinning) }
    }

    /// Stock's `kern_sigprocmask`, for the running thread.
    public mutating func changeMask(of name: ListedThread, to mask: SignalSet, _ spinning: inout Spinning) {
        let blocked = mask.asMask.subtracting(standing(of: name).mask)
        storeMask(mask.asMask, of: name)
        passOn(blocked, &spinning)
        lookAgain(name, &spinning)
    }

    /// For a thread that ends: its own signals are thrown away, and what it would have taken
    /// of the process's is passed on. It is marked as ending, or off the list, already. True
    /// if a stop that it has not taken is now done for the parked ones: `tellOfStop` is due,
    /// and `outside` is read with the tree's lock, as for every post.
    public mutating func leave(
        _ name: ListedThread, _ outside: SignalCondition, _ spinning: inout Spinning
    ) -> Bool {
        let mask = standing(of: name).mask
        throwAway(.all, of: name)
        passOn(SignalSet.all.subtracting(mask), &spinning)
        return settleStop(outside)
    }

    /// For a thread that parks and may not look for long, as in `vfork`'s wait: it marks
    /// itself, passes on, and takes a stop that nobody else would. True and `outside` as for
    /// `leave`.
    public mutating func park(
        _ name: ListedThread, _ outside: SignalCondition, _ spinning: inout Spinning
    ) -> Bool {
        storeParked(true, of: name)
        passOn(SignalSet.all.subtracting(standing(of: name).mask), &spinning)
        return settleStop(outside)
    }

    /// What the thread would act on, after what is ignored is thrown away. A terminal's stop
    /// comes out as a stop unless `outside` has `orphaned`. `alsoBlocked` is what
    /// `sigfastblock` holds back beside the mask.
    public mutating func peekSignal(
        for name: ListedThread, _ outside: SignalCondition, alsoBlocked: SignalSet = .none
    ) -> NextSignal {
        let condition = condition(outside)
        let own = pending(of: name), process = pending(of: nil), its = standing(of: name)
        let mask = its.mask | its.alsoBlocked | alsoBlocked
        let next = nextSignal(own: own, process: process, blocked: mask, condition) { action(of: $0) }
        if !next.discarded.isEmpty {
            throwAway(next.discarded, of: name)
            throwAway(next.discarded, of: nil)
        }
        return next
    }

    /// The same, and takes it. A stop is done here: the process is stopped, and every thread
    /// is asked to stop.
    public mutating func takeSignal(
        for name: ListedThread, _ outside: SignalCondition, alsoBlocked: SignalSet = .none,
        _ spinning: inout Spinning
    ) -> TakenSignal? {
        let next = peekSignal(for: name, outside, alsoBlocked: alsoBlocked)
        guard let signal = next.signal else { return nil }
        if next.taking == .stop {
            throwAway(SignalSet(signal), of: name)
            throwAway(SignalSet(signal), of: nil)
            stop(by: signal)
            var at = firstThread()
            while let other = at {
                ask(other, .stop, &spinning)
                at = thread(after: other)
            }
            return TakenSignal(taking: .stop, info: SignalInfo(signal, .none), action: action(of: signal))
        }
        let info = dequeue(signal, of: name) ?? dequeue(signal, of: nil) ?? SignalInfo(signal, .none)
        return TakenSignal(taking: next.taking, info: info, action: action(of: signal))
    }
}

/// The processes and their records about their children: what the tree's lock guards, and
/// through it each process's lock. Never two of those at once.
///
/// **The record is on the queue of the child's current parent, or on none.**
public protocol SignalFamily: ~Copyable {
    associatedtype Target: SignalTarget & ~Copyable
    associatedtype Member

    mutating func parent(of member: Member) -> Member?
    mutating func number(of member: Member) -> Int32
    /// `system`, `orphaned` and `exiting`: what the process's lock does not guard.
    mutating func outside(_ member: Member) -> SignalCondition
    /// Takes its lock, and lends this back.
    mutating func withSignals<R>(
        of member: Member, _ spinning: inout Spinning, _ body: (inout Self, inout Target, inout Spinning) -> R
    ) -> R
    /// Those that wait for something to happen to one of its children.
    mutating func wakeWaiters(of member: Member, _ spinning: inout Spinning)
    /// Its stopped threads.
    mutating func wakeStopped(of member: Member, _ target: inout Target, _ spinning: inout Spinning)

    // The record about `child`, with the lock of the process that is its parent.
    mutating func isRecordQueued(_ child: Member, _ parent: inout Target) -> Bool
    mutating func writeRecord(_ child: Member, _ parent: inout Target, _ info: SignalInfo)
    mutating func queueRecord(_ child: Member, _ parent: inout Target)
    mutating func unqueueRecord(_ child: Member, _ parent: inout Target)
    mutating func handRecord(_ child: Member, _ parent: inout Target, to next: Member)

    // Requirements, so that a model can plant a bug in one. The defaults are
    // `takeRecordOff` and `takeRecordAlong`.
    mutating func withdrawChildSignal(_ child: Member, _ spinning: inout Spinning)
    mutating func moveChildSignal(_ child: Member, to next: Member, _ spinning: inout Spinning)
}

extension SignalFamily where Self: ~Copyable {
    /// Stock's `sigparent`: rewritten in place when it is queued already.
    public mutating func tellParent(_ child: Member, _ info: SignalInfo, _ spinning: inout Spinning) {
        guard let parent = parent(of: child) else { return }
        let condition = outside(parent)
        withSignals(of: parent, &spinning) { family, target, spinning in
            let isQueued = family.isRecordQueued(child, &target)
            family.writeRecord(child, &target, info)
            if isQueued { return }
            _ = target.post(.child, to: nil, current: 0, condition, &spinning) { target, _ in
                family.queueRecord(child, &target)
            }
        }
    }

    /// Takes the record off: for `wait` before the tree lets go of the child, and for a stop
    /// after a continue.
    public mutating func withdrawChildSignal(_ child: Member, _ spinning: inout Spinning) {
        takeRecordOff(child, &spinning)
    }

    public mutating func takeRecordOff(_ child: Member, _ spinning: inout Spinning) {
        guard let parent = parent(of: child) else { return }
        withSignals(of: parent, &spinning) { family, target, _ in family.unqueueRecord(child, &target) }
    }

    /// Before the child's parent changes to `next`: stock's `proc_reparent`.
    public mutating func moveChildSignal(_ child: Member, to next: Member, _ spinning: inout Spinning) {
        takeRecordAlong(child, to: next, &spinning)
    }

    public mutating func takeRecordAlong(_ child: Member, to next: Member, _ spinning: inout Spinning) {
        guard let parent = parent(of: child) else { return }
        withSignals(of: parent, &spinning) { family, target, _ in
            family.unqueueRecord(child, &target)
            family.handRecord(child, &target, to: next)
        }
    }

    private mutating func childInfo(_ child: Member, _ code: SignalInfo.Code, _ status: Int32,
                                    _ user: UInt32) -> SignalInfo {
        var info = SignalInfo(.child, code)
        info.process = number(of: child)
        info.user = user
        info.status = status
        return info
    }

    /// Stock's `childproc_jobstate`: the waiters are woken, and the signal is sent unless the
    /// parent has `SA_NOCLDSTOP`.
    private mutating func tellJobState(_ child: Member, _ info: SignalInfo, _ spinning: inout Spinning) {
        guard let parent = parent(of: child) else { return }
        wakeWaiters(of: parent, &spinning)
        let hears = withSignals(of: parent, &spinning) { _, target, _ in
            !target.action(of: .child).flags.contains(.noChildStop)
        }
        if hears { tellParent(child, info, &spinning) }
    }

    /// Tells the parent of a stop, once, when every thread counts as stopped. For whoever may
    /// have made that complete: the last thread that stops or leaves, or the sender.
    public mutating func tellOfStop(_ member: Member, _ spinning: inout Spinning) {
        var user: UInt32 = 0
        let signal = withSignals(of: member, &spinning) { _, target, _ -> Signal? in
            if !target.isStopped || !target.isHalted(countingEnding: true) { return nil }
            user = target.realUser
            return target.takeUntoldStop()
        }
        guard let signal else { return }
        tellJobState(member, childInfo(member, .stopped, signal.rawValue, user), &spinning)
    }

    /// Stock's `childproc_exited`, and the wake-up of the parent's `wait`. Who collects the
    /// zombie is decided before.
    public mutating func tellOfExit(_ child: Member, _ code: SignalInfo.Code, status: Int32,
                                    _ spinning: inout Spinning) {
        let user = withSignals(of: child, &spinning) { _, target, _ in target.realUser }
        tellParent(child, childInfo(child, code, status, user), &spinning)
        if let parent = parent(of: child) { wakeWaiters(of: parent, &spinning) }
    }

    /// Posts to a process, or with `thread` to the one of its threads with that number,
    /// which is looked for under the same hold, and does all that this means for others.
    /// `enqueue` as for `SignalTarget.post`.
    @discardableResult
    public mutating func deliverPost(
        _ signal: Signal, to member: Member, thread: Int32?, current: UInt64,
        _ spinning: inout Spinning, _ enqueue: (inout Target, Target.ListedThread?) -> Void
    ) -> PostResult {
        let condition = outside(member)
        var user: UInt32 = 0
        var withdraws = false
        let result = withSignals(of: member, &spinning) { family, target, spinning -> PostResult in
            var name: Target.ListedThread? = nil
            if let thread {
                name = target.threadNumbered(thread)
                if name == nil {
                    var missing = PostResult()
                    missing.isThreadMissing = true
                    return missing
                }
            }
            let result = target.post(signal, to: name, current: current, condition, &spinning, enqueue)
            if result.withdrawsContinue { withdraws = target.takeContinued() }
            if result.resumed {
                family.wakeStopped(of: member, &target, &spinning)
                // `SIGKILL`'s sender tells nobody.
                if result.wasHalted && signal == .resume {
                    target.noteContinued()
                    user = target.realUser
                }
            }
            return result
        }
        if withdraws { withdrawChildSignal(member, &spinning) }
        if result.resumed && result.wasHalted && signal == .resume {
            tellJobState(member, childInfo(member, .continued, Signal.resume.rawValue, user), &spinning)
        }
        if result.stopped { tellOfStop(member, &spinning) }
        return result
    }
}
