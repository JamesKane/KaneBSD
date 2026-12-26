// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// Between taking a signal that has a handler and entering it, the signals that a trap forces,
// `sigaltstack` and `sigfastblock` (docs/lld/process-lifecycle.md, Delivery). The frame
// itself is the contract's, in L6.

/// What a signal's frame says, beside the registers.
public struct Delivery: BitwiseCopyable, Sendable {
    public var info: SignalInfo
    public var action: SignalAction
    /// What `sigreturn` puts back: the mask from before `sigsuspend` and its like, if one
    /// waits to be put back.
    public var mask: SignalSet
    public var stack: AlternateStack
    /// Where the handler returns to.
    public var code: UInt64
    /// The frame is set to make the call again, and is to say `EINTR` instead, before the
    /// signal's frame takes it.
    public var interruptsCall: Bool
}

/// What came of telling the word that something waits.
private enum Marked {
    case marked
    /// The thread is asked to end or to stop, and tries another time.
    case gaveUp
    case failed(isWrite: Bool)
}

/// What a forced signal does.
private enum Forced {
    case enter(SignalAction)
    case post
    case nothing
}

extension ProgramThread {
    private borrowing func signals<R>(
        _ context: inout Sleepable, _ body: (inout ThreadSignals) -> R
    ) -> R {
        locked(&context) { state, name, _ in
            name.withObject(&state) { thread, state in thread.share.withValue(&state) { body(&$0.signals) } }
        }
    }

    /// The old mask is used up here: the frame has it from now on.
    public borrowing func beginDelivery(_ taken: TakenSignal, _ context: inout Sleepable) -> Delivery {
        locked(&context) { state, name, _ in
            let code = state.image.signalCode
            return name.withObject(&state) { thread, state in
                thread.share.withValue(&state) { share in
                    let mask = share.signals.maskBefore ?? share.signals.mask
                    let interruptsCall = share.signals.callEndsByHandler
                    share.signals.maskBefore = nil
                    share.signals.callEndsByHandler = false
                    return Delivery(info: taken.info, action: taken.action, mask: mask,
                                    stack: share.signals.alternateStack, code: code, interruptsCall: interruptsCall)
                }
            }
        }
    }

    /// Stock's `postsig_done`, once the frame is written: the handler's mask, and
    /// `SA_RESETHAND`.
    public borrowing func finishDelivery(_ signal: Signal, _ context: inout Sleepable) {
        locked(&context) { state, name, spinning in
            let after = state.signals.actions.deliver(signal, mask: state.standing(of: name).mask)
            state.changeMask(of: name, to: after.mask, &spinning)
        }
    }

    /// The frame could not be written: the process is killed by `SIGILL`, whatever it does
    /// with that signal, as stock's `sigexit`.
    public borrowing func failDelivery(_ context: inout Sleepable) {
        let mustPost = lockedWithTree(&context) { _, target, name, spinning in
            if target.noteKind(of: name) != nil || target.standing(of: name).isEnding { return false }
            if let gathering = target.gathering {
                // `execve` or `fork` has the others: this one takes it when they go on.
                return gathering.kind != .end
            }
            _ = beginGathering(.end, clearsStop: true, &target, name, &spinning)
            target.noteKilled(by: .illegalInstruction, hasCore: true, of: name)
            setOwnAttention(.end)
            return false
        }
        if !mustPost { return }
        locked(&context) { state, name, _ in
            state.signals.actions[.illegalInstruction].handler = 0
            var mask = state.standing(of: name).mask
            mask.remove(.illegalInstruction)
            state.storeMask(mask, of: name)
        }
        postToSelf(SignalInfo(.illegalInstruction, .kernel), &context)
    }

    private borrowing func postToSelf(_ info: SignalInfo, _ context: inout Sleepable) {
        processTree.value.withLock(&context) { tree, spinning in
            do throws(Errno) {
                try tree.postSignal(info, to: ProcessRef(process, &tree), thread: id, current: serial, &spinning)
            } catch {
                // The running thread is there, and nothing must be queued.
            }
        }
    }

    /// Stock's `trapsignal`: a signal that the thread's own instruction or call has earned. A
    /// thread that blocks it, or a process that ignores it, would do the same again for ever:
    /// then it is unblocked and takes its default action.
    ///
    /// With `entersAtOnce`, a handler that may run is given back, to be entered before
    /// anything that waits. Else, and in every other case, the signal is posted.
    public borrowing func forceSignal(
        _ info: SignalInfo, entersAtOnce: Bool, _ caller: inout Caller, _ context: inout Sleepable
    ) -> TakenSignal? {
        // A word that cannot be read is a signal of its own, which is posted.
        _ = readFastBlock(&caller, entersAtOnce: false, &context)
        return force(info, entersAtOnce: entersAtOnce, &context)
    }

    private borrowing func force(
        _ info: SignalInfo, entersAtOnce: Bool, _ context: inout Sleepable
    ) -> TakenSignal? {
        let forced = locked(&context) { state, name, _ -> Forced in
            let its = state.standing(of: name)
            if its.isEnding { return .nothing }
            let signal = info.signal
            let isBlocked = (its.mask | its.alsoBlocked).contains(signal)
            let action = state.action(of: signal)
            if action.isCaught && !isBlocked { return entersAtOnce ? .enter(action) : .post }
            if isBlocked || action.isIgnore {
                var mask = its.mask
                mask.remove(signal)
                state.storeMask(mask, of: name)
                state.signals.actions[signal].handler = 0
                name.withObject(&state) { thread, state in
                    thread.share.withValue(&state) { $0.signals.fastBlock = FastBlock() }
                }
            }
            return .post
        }
        switch forced {
        case .enter(let action): return TakenSignal(taking: .handle, info: info, action: action)
        case .post: postToSelf(info, &context)
        case .nothing: break
        }
        return nil
    }

    // MARK: sigaltstack

    /// `sigaltstack`, where the program's stack pointer is `stackPointer`: with `new`, its
    /// address, size and flags, and `minimum`, the ISA's `MINSIGSTKSZ`. Gives back what was
    /// there before. `EPERM`, `EINVAL`, `ENOMEM`, and then nothing is changed.
    public borrowing func alternateStack(
        change new: (address: UInt64, size: UInt64, flags: Int32)?, at stackPointer: UInt64, minimum: UInt64,
        _ context: inout Sleepable
    ) throws(Errno) -> (address: UInt64, size: UInt64, flags: Int32) {
        var refusal: Errno? = nil
        let old = signals(&context) { signals in
            let old = signals.alternateStack.report(at: stackPointer)
            if let new {
                do throws(Errno) {
                    try signals.alternateStack.change(
                        address: new.address, size: new.size, flags: new.flags, at: stackPointer, minimum: minimum)
                } catch {
                    refusal = error
                }
            }
            return old
        }
        if let refusal { throw refusal }
        return old
    }

    /// `sigreturn`'s and `sigprocmask`'s `SIG_SETMASK`.
    public borrowing func setSignalMask(_ mask: SignalSet, _ context: inout Sleepable) {
        locked(&context) { state, name, spinning in state.changeMask(of: name, to: mask, &spinning) }
    }

    // MARK: sigfastblock

    /// `SIGFASTBLOCK_SETPTR`. `EBUSY` when there is a word already, `EINVAL` for one that is
    /// not aligned.
    public borrowing func setFastBlock(_ word: UInt64, _ context: inout Sleepable) throws(Errno) {
        let refusal = signals(&context) { signals -> Errno? in
            if signals.fastBlock.word != nil { return .EBUSY }
            if word & 3 != 0 { return .EINVAL }
            signals.fastBlock.word = word
            return nil
        }
        if let refusal { throw refusal }
    }

    /// `SIGFASTBLOCK_UNBLOCK`: the program has brought its count to zero and found a signal
    /// held back. `EINVAL` without a word, `EFAULT`, `EBUSY` when the word is not the bare
    /// pending bit.
    public borrowing func unblockFastBlock(_ caller: inout Caller, _ context: inout Sleepable) throws(Errno) {
        guard let word = signals(&context, { $0.fastBlock.word }) else { throw .EINVAL }
        var isDone = false
        while !isDone {
            do throws(Errno) {
                let found = try caller.space.object.compareExchange(
                    UserInOut(truncatingIfNeeded: UInt(word)), expected: FastBlock.pendingBit, desired: 0, &context)
                if !found.wasStored && found.old != FastBlock.pendingBit { throw .EBUSY }
                // Else the CPU has lost its reservation, and it is tried again.
                isDone = found.wasStored
            } catch {
                if error == .EFAULT { forgetFastBlock(&context) }
                throw error
            }
        }
        signals(&context) { $0.fastBlock.value = 0 }
        lookAfterFastBlock(&context)
    }

    /// `SIGFASTBLOCK_UNSETPTR`. `EINVAL` without a word, `EFAULT`, `EBUSY` while it counts.
    public borrowing func unsetFastBlock(_ caller: inout Caller, _ context: inout Sleepable) throws(Errno) {
        guard let word = signals(&context, { $0.fastBlock.word }) else { throw .EINVAL }
        let found: UInt32
        do throws(Errno) {
            found = try caller.space.object.fetch(UInt32.self, UserInput(truncatingIfNeeded: UInt(word)), &context)
        } catch {
            forgetFastBlock(&context)
            throw error
        }
        signals(&context) { $0.fastBlock.read(found) }
        if found != 0 && found != FastBlock.pendingBit { throw .EBUSY }
        forgetFastBlock(&context)
    }

    /// Stock's `sigfastblock_clear`.
    private borrowing func forgetFastBlock(_ context: inout Sleepable) {
        signals(&context) { $0.fastBlock = FastBlock() }
        lookAfterFastBlock(&context)
    }

    /// After it has stopped holding: this thread looks again, and others are asked for what
    /// it does not take.
    private borrowing func lookAfterFastBlock(_ context: inout Sleepable) {
        locked(&context) { state, name, spinning in
            state.passOn(state.standing(of: name).mask, &spinning)
            state.lookAgain(name, &spinning)
        }
    }

    /// Reads the word, if there is one. A word that cannot be read is forgotten, and earns
    /// `SIGSEGV`: with `entersAtOnce`, the handler that is to be entered for it.
    public borrowing func readFastBlock(
        _ caller: inout Caller, entersAtOnce: Bool, _ context: inout Sleepable
    ) -> TakenSignal? {
        guard let word = signals(&context, { $0.fastBlock.word }) else { return nil }
        do throws(Errno) {
            let found = try caller.space.object.fetch(UInt32.self, UserInput(truncatingIfNeeded: UInt(word)), &context)
            signals(&context) { $0.fastBlock.read(found) }
            return nil
        } catch {
            return failFastBlock(word, isWrite: false, entersAtOnce: entersAtOnce, &context)
        }
    }

    private borrowing func failFastBlock(
        _ word: UInt64, isWrite: Bool, entersAtOnce: Bool, _ context: inout Sleepable
    ) -> TakenSignal? {
        // First, so that the signal's own delivery does not come here again.
        forgetFastBlock(&context)
        var info = SignalInfo(.segmentation, SignalInfo.Code(rawValue: isWrite ? 2 : 1))  // SEGV_ACCERR, SEGV_MAPERR
        info.address = word
        return force(info, entersAtOnce: entersAtOnce, &context)
    }

    /// Stock's `sigfastblock_setpend`: a word that holds signals back is told so, and what
    /// is pending for the process goes to another thread that may take it.
    public borrowing func settleFastBlock(_ caller: inout Caller, _ context: inout Sleepable) -> TakenSignal? {
        let found = locked(&context) { state, name, _ -> (word: UInt64, held: SignalSet)? in
            let its = state.standing(of: name)
            let held = ((state.pending(of: name) | state.pending(of: nil)) & its.alsoBlocked).subtracting(its.mask)
            return name.withObject(&state) { thread, state in
                thread.share.withValue(&state) { share in
                    if !held.isEmpty { share.signals.fastBlock.isPending = true }
                    guard share.signals.fastBlock.isPending, let word = share.signals.fastBlock.word else { return nil }
                    return (word, held)
                }
            }
        }
        guard let (word, held) = found else { return nil }
        switch markPending(word, &caller, &context) {
        case .marked: break
        case .gaveUp:
            // After the stop, the way back tells the word.
            setOwnAttention(.mask)
            return nil
        case .failed(let isWrite): return failFastBlock(word, isWrite: isWrite, entersAtOnce: true, &context)
        }
        let serial = serial
        locked(&context) { state, name, spinning in
            var left = state.pending(of: nil) & held
            while let signal = left.first {
                left.remove(signal)
                var at = state.firstThread()
                while let other = at {
                    let its = state.standing(of: other)
                    if its.serial != serial && !its.isEnding && !its.mask.contains(signal) {
                        state.ask(other, .signal, &spinning)
                        break
                    }
                    at = state.thread(after: other)
                }
            }
            // The count may have come to zero since it was read.
            if state.standing(of: name).alsoBlocked.isEmpty { state.lookAgain(name, &spinning) }
        }
        return nil
    }

    /// Sets the pending bit in the program's word.
    private borrowing func markPending(
        _ word: UInt64, _ caller: inout Caller, _ context: inout Sleepable
    ) -> Marked {
        var old: UInt32
        do throws(Errno) {
            old = try caller.space.object.fetch(UInt32.self, UserInput(truncatingIfNeeded: UInt(word)), &context)
        } catch {
            return .failed(isWrite: false)
        }
        while true {
            // The program changes its count without the kernel, so this may take a few tries.
            // A thread that is asked to end or to stop does not go on for ever.
            do throws(Errno) {
                let found = try caller.space.object.compareExchange(
                    UserInOut(truncatingIfNeeded: UInt(word)), expected: old, desired: old | FastBlock.pendingBit,
                    &context)
                if found.wasStored { break }
                old = found.old
            } catch {
                return .failed(isWrite: true)
            }
            if ownAttention() & (.end | .stop) != .none { return .gaveUp }
        }
        signals(&context) {
            $0.fastBlock.read(old)
            $0.fastBlock.isPending = false
        }
        return .marked
    }
}

// MARK: For the way back

extension ProgramThread {
    public borrowing func readFastBlock(_ context: inout Sleepable) {
        if signals(&context, { $0.fastBlock.word }) == nil { return }
        let taken = withCaller(&context) { caller, context in
            readFastBlock(&caller, entersAtOnce: true, &context)
        }
        if let taken { deliver(taken, &context) }
    }

    public borrowing func settleFastBlock(_ context: inout Sleepable) {
        if signals(&context, { $0.fastBlock.word }) == nil { return }
        let taken = withCaller(&context) { caller, context in settleFastBlock(&caller, &context) }
        if let taken { deliver(taken, &context) }
    }
}
