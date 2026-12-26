// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// The way back to a program, and the ends of a thread (docs/lld/syscall-path.md, The way back
// to a program; docs/lld/process-lifecycle.md, Gathering the threads and Exit).

private enum Signalled {
    case done
    /// The signal that was taken has a handler.
    case deliver(TakenSignal)
}

extension ThreadHost where Self: ~Copyable {
    public borrowing func waitsOut(_ kind: Gathering.Kind) -> Bool { isWaitedOut(kind) }

    /// A `fork` or an `execve` that fails must not lose an exit.
    public borrowing func isWaitedOut(_ kind: Gathering.Kind) -> Bool { kind == .boundary }

    /// One pass over what `attention` asks for, in stock's order as far as a program can see
    /// it: *end*, *signal*, *mask*, *stop*. A bit is cleared before the look, so that a
    /// poster who comes later sets it again. The caller looks at `attention` again.
    public borrowing func returnToUser(_ context: inout Sleepable) -> Boundary {
        if ownAttention().contains(.end) { return endStep(&context) ? .neverAgain : .goOn }
        if ownAttention().contains(.signal) { signalStep(&context) }
        // A signal that kills has made this thread the one that exits.
        if ownAttention().contains(.end) { return .goOn }
        if ownAttention().contains(.mask) {
            maskStep(&context)
            settleFastBlock(&context)
        }
        if ownAttention() & (.stop | .traced) != .none { stopAtBoundary(&context) }
        return .goOn
    }

    /// True when the thread has ended all it had.
    @inline(never) private borrowing func endStep(_ context: inout Sleepable) -> Bool {
        clearOwnAttention(.end)
        let note = locked(&context) { target, name, _ in target.noteKind(of: name) }
        switch note {
        case .process: return exitStep(&context)
        case .thread: break
        case nil:
            let isEnding = locked(&context) { target, name, _ in target.standing(of: name).isEnding }
            precondition(isEnding, "a thread is told to end by nobody")
        }
        leaveProcess(&context)
        return true
    }

    /// Step 1 of exit, and the thread's own end after the rest.
    @inline(never) private borrowing func exitStep(_ context: inout Sleepable) -> Bool {
        switch startGathering(.end, clearsStop: true, &context) {
        case .mine:
            waitUntilAlone(&context)
            exit(&context)
            endGathering(&context)
        case .taken(let kind):
            // Another ends the process, with its own status, or it is `execve`'s commit and
            // the exit is overtaken.
            if !waitsOut(kind) { break }
            // Parked, or the gatherer would wait for this thread.
            park(&context)
            if unpark(&context) { setOwnAttention(.end) }
            // The note is there, and *end* is set: the next pass tries again.
            return false
        }
        leaveProcess(&context)
        return true
    }

    /// Takes signals until there is none to act on.
    @inline(never) private borrowing func signalStep(_ context: inout Sleepable) {
        clearOwnAttention(.signal)
        readFastBlock(&context)
        while case .deliver(let taken) = takeOne(&context) { deliver(taken, &context) }
        settleFastBlock(&context)
    }

    @inline(never) private borrowing func takeOne(_ context: inout Sleepable) -> Signalled {
        lockedWithTree(&context) { outside, target, name, spinning in
            // A thread on its way out takes none.
            if target.noteKind(of: name) != nil || target.standing(of: name).isEnding { return .done }
            if let gathering = target.gathering, gathering.kind == .end { return .done }
            let next = target.peekSignal(for: name, outside)
            guard let signal = next.signal else { return .done }
            switch next.taking {
            case .end(let hasCore):
                // It stays pending until this thread gathers: another that does may be
                // `execve`'s commit, whose new program gets it.
                if target.gathering != nil {
                    setOwnAttention(.stop | .signal)
                    return .done
                }
                _ = beginGathering(.end, clearsStop: true, &target, name, &spinning)
                _ = target.takeSignal(for: name, outside, &spinning)
                target.noteKilled(by: signal, hasCore: hasCore, of: name)
                setOwnAttention(.end)
                return .done
            case .stop:
                _ = target.takeSignal(for: name, outside, &spinning)
                return .done
            case .handle:
                guard let taken = target.takeSignal(for: name, outside, &spinning) else { return .done }
                return .deliver(taken)
            case .discard, .hold:
                return .done
            }
        }
    }

    /// The old mask of `sigsuspend` and its like, if no delivery has used it up.
    @inline(never) private borrowing func maskStep(_ context: inout Sleepable) {
        clearOwnAttention(.mask)
        locked(&context) { target, name, spinning in
            if let mask = target.takeMaskBefore(of: name) { target.changeMask(of: name, to: mask, &spinning) }
        }
    }

    public borrowing func leaveProcess(_ context: inout Sleepable) { leaveInOrder(&context) }

    /// The thread takes the kernel's root, empties what it has lent, and only then leaves
    /// the list and wakes the gatherer.
    public borrowing func leaveInOrder(_ context: inout Sleepable) {
        leaveMemory()
        release(&context)
        takeOffList(&context)
    }

    /// Off the process's list: what was sent to it is thrown away, what it would have taken
    /// of the process's is passed on, and a stop that only it was there to take is taken.
    @inline(never) public borrowing func takeOffList(_ context: inout Sleepable) {
        let isStopped = lockedWithTree(&context) { outside, target, name, spinning in
            target.storeEnding(of: name)
            _ = target.leave(name, outside, &spinning)
            target.unlink(name)
            if target.gathering != nil { wake(.gathered, &target, &spinning) }
            return target.isStopped
        }
        if isStopped { tellOfStop(&context) }
    }

    /// `thr_exit`. False: it is the last thread, and the call returns: libthr then calls
    /// `_exit`. Else it is marked, so that two that end at once cannot both go, and the way
    /// back ends it.
    public borrowing func exitThread(_ context: inout Sleepable) -> Bool {
        locked(&context) { target, name, _ in
            var at = target.firstThread()
            var isLast = true
            let mine = target.standing(of: name).serial
            while let other = at {
                let its = target.standing(of: other)
                if its.serial != mine && !its.isEnding { isLast = false }
                at = target.thread(after: other)
            }
            if isLast { return false }
            target.storeEnding(of: name)
            target.noteThreadExit(of: name)
            setOwnAttention(.end)
            return true
        }
    }

    /// The first thing that a new thread does, which whoever made it has put on the list: it
    /// asks itself for what is under way, since nobody could ask it before it was there.
    public borrowing func begin(_ context: inout Sleepable) {
        locked(&context) { target, name, spinning in askUnderWay(&target, name, &spinning) }
    }

    public borrowing func askUnderWay(
        _ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning
    ) {
        askForWhatIsUnderWay(&target, name, &spinning)
    }

    public borrowing func askForWhatIsUnderWay(
        _ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning
    ) {
        if target.standing(of: name).isEnding { target.ask(name, .end, &spinning) }
        if target.gathering(byOtherThan: name) == .boundary || target.isStopped { target.ask(name, .stop, &spinning) }
        target.lookAgain(name, &spinning)
    }
}
