// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Vfs

// What the signal calls ask of the running thread, and of those it sends to
// (docs/lld/process-lifecycle.md, Signals). Stock's rules are in sys/kern/kern_sig.c.

extension ProgramThread {
    /// `sigaction`: what `signal` had, and `new` in its place. `EINVAL`, and nothing changed.
    public borrowing func signalAction(
        _ signal: Signal, change new: SignalAction?, _ context: inout Sleepable
    ) throws(Errno) -> SignalAction {
        let isFirst = process.object.id == 1
        var refusal: Errno? = nil
        let old = locked(&context) { state, _, _ in
            let old = state.signals.actions[signal]
            if let new {
                do throws(Errno) {
                    let thrown = try state.signals.actions.set(new, for: signal, isFirstProcess: isFirst)
                    state.throwAwayEverywhere(thrown)
                } catch {
                    refusal = error
                }
            }
            return old
        }
        if let refusal { throw refusal }
        return old
    }

    /// `sigprocmask`: the mask as it was. `how` is `SIG_BLOCK` (1), `SIG_UNBLOCK` (2) or
    /// `SIG_SETMASK` (3), and without `set` nothing is changed. `EINVAL`.
    public borrowing func signalMask(
        how: Int32, _ set: SignalSet?, _ context: inout Sleepable
    ) throws(Errno) -> SignalSet {
        if set != nil && (how < 1 || how > 3) { throw .EINVAL }
        return locked(&context) { state, name, spinning in
            let old = state.standing(of: name).mask
            if let set {
                let new = how == 1 ? old | set : how == 2 ? old.subtracting(set) : set
                state.changeMask(of: name, to: new, &spinning)
            }
            return old
        }
    }

    /// `sigpending`: what waits for the thread or for its process.
    public borrowing func pendingSignals(_ context: inout Sleepable) -> SignalSet {
        locked(&context) { state, name, _ in state.pending(of: name) | state.pending(of: nil) }
    }

    /// Waits for a signal that the mask lets in, or for `deadline`.
    private borrowing func sleepForSignal(_ deadline: UInt64?, _ context: inout Sleepable) throws(WaitEnd) {
        let _: Bool = try process.object.state.wait(
            on: process.object.signalWaits, &context, reason: "pause", deadline: deadline, endsFor: .signals
        ) { _, _ -> Bool? in nil }
    }

    /// `sigsuspend`: waits with `mask` until a handler has run. The way back puts the old
    /// mask back. It always throws `interrupted` with a restart: what delivers a signal makes
    /// that `EINTR` (`ThreadSignals.callEndsByHandler`), and a stop begins the wait again.
    public borrowing func suspendForSignal(_ mask: SignalSet, _ context: inout Sleepable) throws(Failure) {
        locked(&context) { state, name, spinning in
            let old = state.standing(of: name).mask
            name.withObject(&state) { thread, state in
                thread.share.withValue(&state) { share in
                    share.signals.maskBefore = old
                    share.signals.callEndsByHandler = true
                }
            }
            state.changeMask(of: name, to: mask, &spinning)
        }
        setOwnAttention(.mask)
        do throws(WaitEnd) {
            try sleepForSignal(nil, &context)
        } catch {
            throw .interrupted(restart: true)
        }
    }

    /// Takes a pending signal of `wanted`, the thread's own before the process's. One whose
    /// default action stops is left: stock's `cursig` has stopped for it by then.
    private borrowing func takeWanted(_ wanted: SignalSet, _ context: inout Sleepable) -> SignalInfo? {
        locked(&context) { state, name, _ -> SignalInfo? in
            var left = (state.pending(of: name) | state.pending(of: nil)) & wanted
            while let signal = left.first {
                left.remove(signal)
                if signal.defaultAction == .stop && state.action(of: signal).isDefault { continue }
                if let info = state.dequeue(signal, of: name) ?? state.dequeue(signal, of: nil) { return info }
            }
            return nil
        }
    }

    /// `sigwait`, `sigwaitinfo` and `sigtimedwait`: stock's `kern_sigtimedwait`. Lets the
    /// signals of `wanted` in for the time of the wait, so that who posts one wakes it. It
    /// never begins again: `EINTR`, `EAGAIN` at `deadline`, and `EINVAL` for a time that is
    /// not one, which stock says only when nothing is pending.
    @inline(never) public borrowing func waitForSignal(
        _ wanted: SignalSet, deadline: UInt64?, isTimeValid: Bool, _ context: inout Sleepable
    ) throws(Errno) -> SignalInfo {
        let wanted = wanted.asMask
        let old = locked(&context) { state, name, spinning in
            let old = state.standing(of: name).mask
            state.changeMask(of: name, to: old.subtracting(wanted), &spinning)
            return old
        }
        var found: SignalInfo? = nil
        var end: Errno? = nil
        while true {
            found = takeWanted(wanted, &context)
            if found != nil || end != nil { break }
            if !isTimeValid { end = .EINVAL; break }
            do throws(WaitEnd) {
                try sleepForSignal(deadline, &context)
            } catch {
                // One more look: the signal that woke it may be a wanted one.
                if case .timedOut = error { end = .EAGAIN } else { end = .EINTR }
            }
        }
        setSignalMask(old, &context)
        if let found { return found }
        throw end ?? .EINTR
    }

    /// The lowest number of a thread of the process that is above `after`, but the caller.
    private borrowing func nextThread(
        of member: ProcessRef, after: Int32, _ tree: inout ProcessTree, _ spinning: inout Spinning
    ) -> Int32? {
        let own = id
        return tree.withSignals(of: member, &spinning) { _, state, _ -> Int32? in
            var best: Int32? = nil
            var at = state.firstThread()
            while let name = at {
                let number = state.standing(of: name).number
                if number > after && number != own && number < (best ?? Int32.max) { best = number }
                at = state.thread(after: name)
            }
            return best
        }
    }

    /// `thr_kill` and `thr_kill2`: to the thread `thread` of the process `pid`, or with -1
    /// to all of its threads but the caller. `number` 0 sends nothing. A `pid` of nil is the
    /// caller's own process, which needs no permission. `ECAPMODE`, `ESRCH`, `EPERM`,
    /// `EINVAL`, in stock's order.
    @inline(never) public borrowing func signalThread(
        _ thread: Int, of pid: Int32?, _ number: Int32, _ context: inout Sleepable
    ) throws(Errno) {
        let own = process.object.id
        var sender: UInt32 = 0
        var isInCapabilityMode = false
        process.object.state.withLock(&context) { state, _ in
            sender = state.credential.object.realUser
            isInCapabilityMode = state.credential.object.isInCapabilityMode
        }
        if let pid, pid != own, isInCapabilityMode { throw .ECAPMODE }
        let isValid = number >= 0 && number <= Signal.last
        let signal = isValid ? Signal(number) : nil
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            var target = caller
            if let pid {
                guard pid > 0, let found = tree.process(numbered: pid) else { throw .ESRCH }
                target = found
                if let refused = tree.refusal(of: signal, by: caller, to: target, &spinning) { throw refused }
            }
            var info = SignalInfo(signal ?? .hangup, .thread)
            info.process = own
            info.user = sender
            if thread == -1 {
                if !isValid { throw .EINVAL }
                var isFound = false
                var last: Int32 = 0
                while let next = nextThread(of: target, after: last, &tree, &spinning) {
                    last = next
                    isFound = true
                    if signal != nil { try tree.postSignal(info, to: target, thread: next, &spinning) }
                }
                if !isFound { throw .ESRCH }
                return
            }
            guard let wanted = Int32(exactly: thread),
                  tree.withSignals(of: target, &spinning, { _, state, _ in state.threadNumbered(wanted) != nil })
            else { throw .ESRCH }
            if !isValid { throw .EINVAL }
            if signal != nil { try tree.postSignal(info, to: target, thread: wanted, &spinning) }
        }
    }

    /// `sigqueue`: a signal with a value, to the process `pid`, or with `isThread` to a
    /// thread of the caller's process. `EINVAL`, `ECAPMODE`, `ESRCH`, `EPERM`, `EAGAIN`.
    @inline(never) public borrowing func queueSignal(
        _ number: Int32, to pid: Int32, isThread: Bool, value: UInt64, _ context: inout Sleepable
    ) throws(Errno) {
        if number < 0 || number > Signal.last || pid <= 0 { throw .EINVAL }
        let own = process.object.id
        var sender: UInt32 = 0
        var isInCapabilityMode = false
        process.object.state.withLock(&context) { state, _ in
            sender = state.credential.object.realUser
            isInCapabilityMode = state.credential.object.isInCapabilityMode
        }
        if pid != own && isInCapabilityMode { throw .ECAPMODE }
        let signal = Signal(number)
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            var target = caller
            var thread: Int32? = nil
            if isThread {
                if tree.withSignals(of: caller, &spinning, { _, state, _ in state.threadNumbered(pid) == nil }) {
                    throw .ESRCH
                }
                thread = pid
            } else {
                guard let found = tree.process(numbered: pid) else { throw .ESRCH }
                target = found
            }
            if let refused = tree.refusal(of: signal, by: caller, to: target, &spinning) { throw refused }
            guard let signal else { return }
            var info = SignalInfo(signal, .queue)
            info.process = own
            info.user = sender
            info.value = value
            try tree.postSignal(info, to: target, thread: thread, mustQueue: true, &spinning)
        }
    }
}
