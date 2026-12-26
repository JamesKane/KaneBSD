// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// One thread needs the others out of the way (docs/lld/process-lifecycle.md, Gathering the
// threads). This file, Stop.swift, ReturnToUser.swift and LookAtAttention.swift are what
// races among the threads of a process, written against `ThreadHost`, so that the model
// checker runs these steps. The kernel's host is in ProgramThread.swift.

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

/// Which note a thread has left for its way back.
public enum EndingKind: Equatable, BitwiseCopyable, Sendable {
    /// `thr_exit`.
    case thread
    /// `_exit`, or a signal that kills.
    case process
}

/// The process's wait lists that its own threads sleep on.
public enum ProcessList: Equatable, Sendable {
    /// The gatherer, until the others are out of the way.
    case gathered
    /// Threads that are parked or stopped.
    case resumed
}

/// What came of asking to gather.
public enum GatherStart: Equatable, Sendable {
    /// The running thread gathers.
    case mine
    /// Another one does, so it goes to the boundary.
    case taken(Gathering.Kind)
}

/// What gathering and stopping need of a process's threads, beside what signals need. All of
/// it is guarded by the process's lock.
public protocol ThreadsTarget: SignalTarget & ~Copyable {
    var gathering: Gathering? { get set }
    mutating func storeStopped(_ isStopped: Bool, of name: ListedThread)
    /// The mark that it is on its way out.
    mutating func storeEnding(of name: ListedThread)
    mutating func noteKind(of name: ListedThread) -> EndingKind?
    /// Leaves the note of a signal that kills.
    mutating func noteKilled(by signal: Signal, hasCore: Bool, of name: ListedThread)
    mutating func noteThreadExit(of name: ListedThread)
    /// The mask that `sigsuspend` and its like put aside, which is no longer noted then.
    mutating func takeMaskBefore(of name: ListedThread) -> SignalSet?
    /// Takes the thread off the list, which drops the list's reference.
    mutating func unlink(_ name: ListedThread)
}

extension ThreadsTarget where Self: ~Copyable {
    /// The gathering that another thread than `name` has.
    public mutating func gathering(byOtherThan name: ListedThread) -> Gathering.Kind? {
        guard let gathering, gathering.gatherer != standing(of: name).serial else { return nil }
        return gathering.kind
    }

    /// Sets *stop* or *end* in every other thread, which ends their waits.
    mutating func ask(othersThan name: ListedThread, for kind: Gathering.Kind, _ spinning: inout Spinning) {
        let mine = standing(of: name).serial
        var at = firstThread()
        while let other = at {
            at = thread(after: other)
            if standing(of: other).serial == mine { continue }
            if kind == .end {
                storeEnding(of: other)
                ask(other, .end, &spinning)
            } else {
                ask(other, .stop, &spinning)
            }
        }
    }

    /// Whether every other thread is parked.
    public mutating func areParked(othersThan name: ListedThread) -> Bool {
        let mine = standing(of: name).serial
        var at = firstThread()
        while let other = at {
            let its = standing(of: other)
            if its.serial != mine && !its.isParked { return false }
            at = thread(after: other)
        }
        return true
    }

    /// Whether no other thread is left.
    public mutating func isAlone(_ name: ListedThread) -> Bool {
        let mine = standing(of: name).serial
        var at = firstThread()
        while let other = at {
            if standing(of: other).serial != mine { return false }
            at = thread(after: other)
        }
        return true
    }
}

/// The running thread of a program, and how it reaches what its process's lock guards.
public protocol ThreadHost: ~Copyable {
    associatedtype Target: ThreadsTarget & ~Copyable

    /// Under the process's lock. `name` is the running thread.
    borrowing func locked<R>(
        _ context: inout Sleepable, _ body: (inout Target, Target.ListedThread, inout Spinning) -> R
    ) -> R
    /// Under the tree's lock and the process's, for whoever may take or settle a signal:
    /// whether the group is orphaned is the tree's affair.
    borrowing func lockedWithTree<R>(
        _ context: inout Sleepable,
        _ body: (SignalCondition, inout Target, Target.ListedThread, inout Spinning) -> R
    ) -> R
    /// Under the process's lock.
    borrowing func wake(_ list: ProcessList, _ target: inout Target, _ spinning: inout Spinning)
    /// Sleeps on `list` until `isDone` says true, which is asked under the process's lock.
    /// False when the thread's end came first, with `endsForEnd`.
    borrowing func sleep(
        on list: ProcessList, endsForEnd: Bool, _ context: inout Sleepable,
        _ isDone: (inout Target, Target.ListedThread, inout Spinning) -> Bool
    ) -> Bool
    /// `SignalFamily.tellOfStop`, with no lock held. It looks again whether there is
    /// anything to tell.
    borrowing func tellOfStop(_ context: inout Sleepable)

    borrowing func ownAttention() -> Attention
    borrowing func setOwnAttention(_ bits: Attention)
    borrowing func clearOwnAttention(_ bits: Attention)

    /// The running thread takes the kernel's root.
    borrowing func leaveMemory()
    /// It empties what it has lent: the last use of files and memory is the gatherer's.
    borrowing func release(_ context: inout Sleepable)
    /// A signal that it has taken and that has a handler. No lock is held.
    borrowing func deliver(_ taken: TakenSignal, _ context: inout Sleepable)
    /// Reads the word of `sigfastblock`, before signals are taken. No lock is held.
    borrowing func readFastBlock(_ context: inout Sleepable)
    /// After signals were taken or held back: the word is told of those that it holds, and
    /// they are passed on.
    borrowing func settleFastBlock(_ context: inout Sleepable)
    /// The exit of the process, from step 2 on. The thread is alone, and no lock is held.
    borrowing func exit(_ context: inout Sleepable)

    // Requirements, so that a model can plant a bug in one. The defaults are
    // `startInOneHold`, `isWaitedOut`, `leaveInOrder`, `lookAfterStop`, `askForWhatIsUnderWay`
    // and nothing.
    borrowing func startGathering(_ kind: Gathering.Kind, clearsStop: Bool, _ context: inout Sleepable) -> GatherStart
    /// Whether an exit waits for a gathering of `kind` and tries again, and does not end.
    borrowing func waitsOut(_ kind: Gathering.Kind) -> Bool
    borrowing func leaveProcess(_ context: inout Sleepable)
    borrowing func goOn(_ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning)
    /// A parked thread has looked, and stays parked. It touches nothing of the process.
    borrowing func stayParked(_ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning)
    borrowing func askUnderWay(_ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning)
}

extension ThreadHost where Self: ~Copyable {
    /// For the models, whose threads have no `sigfastblock`.
    public borrowing func readFastBlock(_ context: inout Sleepable) {}
    public borrowing func settleFastBlock(_ context: inout Sleepable) {}

    public borrowing func startGathering(
        _ kind: Gathering.Kind, clearsStop: Bool, _ context: inout Sleepable
    ) -> GatherStart {
        startInOneHold(kind, clearsStop: clearsStop, &context)
    }

    /// Step 1: who and which is put down, and the others are asked, under one hold of the
    /// lock.
    public borrowing func startInOneHold(
        _ kind: Gathering.Kind, clearsStop: Bool, _ context: inout Sleepable
    ) -> GatherStart {
        locked(&context) { target, name, spinning in
            beginGathering(kind, clearsStop: clearsStop, &target, name, &spinning)
        }
    }

    /// The same, for whoever has the lock.
    borrowing func beginGathering(
        _ kind: Gathering.Kind, clearsStop: Bool, _ target: inout Target, _ name: Target.ListedThread,
        _ spinning: inout Spinning
    ) -> GatherStart {
        let serial = target.standing(of: name).serial
        if let gathering = target.gathering {
            return gathering.gatherer == serial ? .mine : .taken(gathering.kind)
        }
        target.gathering = Gathering(gatherer: serial, kind: kind)
        if clearsStop { target.clearStop() }
        target.ask(othersThan: name, for: kind, &spinning)
        // Those that are stopped inside a wait go on to the boundary.
        wake(.resumed, &target, &spinning)
        return .mine
    }

    /// Gathers the others at the boundary, for `fork` and the start of `execve`. False:
    /// another thread gathers, and the call is made again after that.
    public borrowing func gatherAtBoundary(_ context: inout Sleepable) -> Bool {
        if startGathering(.boundary, clearsStop: false, &context) != .mine {
            // It may have been cleared, and only the bit makes the thread park.
            setOwnAttention(.stop)
            return false
        }
        waitForParked(&context)
        return true
    }

    /// Step 2 of a gathering at the boundary. While it waits the gatherer is parked, so it
    /// counts as stopped, and it goes on only when the process is not.
    @inline(never) borrowing func waitForParked(_ context: inout Sleepable) {
        let isThere = locked(&context) { target, name, _ in
            !target.isStopped && target.areParked(othersThan: name)
        }
        if isThere { return }
        park(&context)
        // Nothing ends these two waits: nobody can gather a gatherer.
        _ = sleep(on: .gathered, endsForEnd: false, &context) { target, name, _ in
            target.areParked(othersThan: name)
        }
        _ = sleep(on: .resumed, endsForEnd: false, &context) { target, name, spinning in
            if target.isStopped { return false }
            target.storeParked(false, of: name)
            goOn(&target, name, &spinning)
            return true
        }
    }

    /// Step 2 of a gathering that ends the others.
    @inline(never) borrowing func waitUntilAlone(_ context: inout Sleepable) {
        _ = sleep(on: .gathered, endsForEnd: false, &context) { target, name, _ in target.isAlone(name) }
    }

    /// Step 3: the gathering is over.
    public borrowing func endGathering(_ context: inout Sleepable) {
        locked(&context) { target, name, spinning in
            let serial = target.standing(of: name).serial
            precondition(target.gathering?.gatherer == serial, "a gathering is ended by another than its gatherer")
            target.gathering = nil
            wake(.resumed, &target, &spinning)
        }
    }

    /// The first part of `execve`'s commit: the gathering at the boundary becomes one that
    /// ends the others, they are waited for, and it is over. A stop stays, and the running
    /// thread stops in its way back.
    public borrowing func endOthers(_ context: inout Sleepable) {
        locked(&context) { target, name, spinning in
            let serial = target.standing(of: name).serial
            precondition(target.gathering?.gatherer == serial && target.gathering?.kind == .boundary,
                         "the others are ended without having been gathered")
            target.gathering = Gathering(gatherer: serial, kind: .end)
            target.ask(othersThan: name, for: .end, &spinning)
            wake(.resumed, &target, &spinning)
        }
        waitUntilAlone(&context)
        locked(&context) { target, _, _ in
            if target.isStopped { setOwnAttention(.stop) }
        }
        endGathering(&context)
    }
}
