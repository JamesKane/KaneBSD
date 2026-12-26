// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// What a terminal asks of the tree, and what the tree keeps for it: each session's
// controlling terminal, by its number, and that terminal's foreground group, both under the
// tree's lock (docs/lld/process-lifecycle.md, Groups and job control). The terminal's own
// lock may be taken inside the tree's, never the other way, so each of these is one step for
// both.

/// A session's controlling terminal.
public struct SessionTerminal: ~Copyable {
    /// 0 for none.
    public var number: UInt64 = 0
    /// Nil once the group's last member has left, and until one is chosen.
    var foreground: Ref<ProcessGroup>? = nil
    public init() {}
}

/// What `tty_wait_background` decides.
public enum BackgroundAnswer: Equatable, Sendable {
    /// It is in the foreground, or the terminal is not its own, or the signal is ignored or
    /// blocked and the call is a write.
    case proceed
    /// `EIO`.
    case refused
    /// Its group has been sent the signal, and it is to wait.
    case signalled
}

/// Stock's `NO_PID`, for a terminal without a foreground group.
private var noGroup: Int32 { 100_000 }

/// The process's session, and its group.
private struct Standing: ~Copyable {
    let session: Ref<Session>
    let group: Ref<ProcessGroup>
}

private func standing(_ process: borrowing Ref<Process>, _ tree: inout ProcessTree) -> Standing? {
    var group: Ref<ProcessGroup>? = process.object.links.withValue(&tree) { $0.group?.share() }
    guard let group = group.take() else { return nil }
    return Standing(session: group.object.session.share(), group: group)
}

private func terminalNumber(_ session: borrowing Ref<Session>, _ tree: inout ProcessTree) -> UInt64 {
    session.object.terminal.withValue(&tree) { $0.number }
}

private func foregroundSerial(_ session: borrowing Ref<Session>, _ tree: inout ProcessTree) -> UInt64 {
    session.object.terminal.withValue(&tree) { $0.foreground?.object.serial ?? 0 }
}

/// The controlling terminal of the process's session, or 0.
public func controllingTerminal(of process: borrowing Ref<Process>, _ context: inout Sleepable) -> UInt64 {
    processTree.value.withLock(&context) { tree, _ in
        guard let found = standing(process, &tree) else { return 0 }
        return terminalNumber(found.session, &tree)
    }
}

/// Stock's `tty_wait_background`, with `signal` `SIGTTIN` for a read and `SIGTTOU` for what
/// writes or changes the terminal `number`.
@inline(never) public func checkForeground(
    _ number: UInt64, of process: borrowing Ref<Process>, signal: Signal, isBlocked: Bool, _ context: inout Sleepable
) -> BackgroundAnswer {
    processTree.value.withLock(&context) { (tree, spinning) -> BackgroundAnswer in
        guard let found = standing(process, &tree) else { return .proceed }
        if terminalNumber(found.session, &tree) != number { return .proceed }
        if foregroundSerial(found.session, &tree) == found.group.object.serial { return .proceed }
        let (isIgnored, isBorrowing) = process.object.state.withLock(&spinning) { state, _ in
            (state.signals.actions[signal].handler == 1, state.isBorrowing)
        }
        if isIgnored || isBlocked { return signal == .terminalOutput ? .proceed : .refused }
        let isOrphaned = found.group.object.links.withValue(&tree) { $0.isOrphaned }
        if isBorrowing || isOrphaned { return .refused }
        tree.signalAll(of: GroupRef(found.group, &tree), SignalInfo(signal, .kernel), &spinning)
        return .signalled
    }
}

/// `TIOCSCTTY`'s part of the tree. `claim` makes the session the terminal's, and says
/// whether it had none. `EPERM` for who leads no session, when its session has another
/// terminal, and when the terminal has another session.
@inline(never) public func takeControllingTerminal(
    _ number: UInt64, by process: borrowing Ref<Process>, _ context: inout Sleepable,
    claim: (borrowing Ref<Session>, inout Spinning) -> Bool
) throws(Errno) {
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        if !tree.isSessionLeader(ProcessRef(process, &tree)) { throw .EPERM }
        guard let found = standing(process, &tree) else { throw .EPERM }
        let has = terminalNumber(found.session, &tree)
        if has == number { return }
        if has != 0 || !claim(found.session, &spinning) { throw .EPERM }
        var group: Ref<ProcessGroup>? = found.group.share()
        found.session.object.terminal.withValue(&tree) { terminal in
            terminal.number = number
            swap(&terminal.foreground, &group)
        }
    }
}

/// `TIOCNOTTY`'s: `ENOTTY` when it is not the caller's terminal, `EPERM` for who does not
/// lead the session.
@inline(never) public func giveUpControllingTerminal(
    _ number: UInt64, by process: borrowing Ref<Process>, _ context: inout Sleepable,
    release: (inout Spinning) -> Void
) throws(Errno) {
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        guard let found = standing(process, &tree), terminalNumber(found.session, &tree) == number
        else { throw .ENOTTY }
        if !tree.isSessionLeader(ProcessRef(process, &tree)) { throw .EPERM }
        clear(found.session, &tree)
        release(&spinning)
    }
}

private func clear(_ session: borrowing Ref<Session>, _ tree: inout ProcessTree) {
    session.object.terminal.withValue(&tree) { terminal in
        terminal.number = 0
        terminal.foreground = nil
    }
}

/// `TIOCSPGRP`: `EPERM` when there is no such group in the caller's session, then `ENOTTY`.
@inline(never) public func setForegroundGroup(
    _ number: UInt64, to group: Int32, by process: borrowing Ref<Process>, _ context: inout Sleepable,
    changed: (inout Spinning) -> Void
) throws(Errno) {
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        let wanted = try tree.foregroundGroup(group, for: ProcessRef(process, &tree)).reference(&tree)
        guard let found = standing(process, &tree), terminalNumber(found.session, &tree) == number
        else { throw .ENOTTY }
        var new: Ref<ProcessGroup>? = wanted.share()
        found.session.object.terminal.withValue(&tree) { swap(&$0.foreground, &new) }
        changed(&spinning)
    }
}

/// `TIOCGPGRP`: `ENOTTY`.
@inline(never) public func foregroundGroupNumber(
    _ number: UInt64, by process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Int32 {
    var result: Int32 = 0
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
        guard let found = standing(process, &tree), terminalNumber(found.session, &tree) == number
        else { throw .ENOTTY }
        result = found.session.object.terminal.withValue(&tree) { $0.foreground?.object.id ?? noGroup }
    }
    return result
}

/// `TIOCGSID`: `ENOTTY`.
@inline(never) public func controllingSessionNumber(
    _ number: UInt64, by process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Int32 {
    var result: Int32 = 0
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
        guard let found = standing(process, &tree), terminalNumber(found.session, &tree) == number
        else { throw .ENOTTY }
        result = found.session.object.id
    }
    return result
}

/// A signal from the terminal `number` to the foreground group of `session`, if it still is
/// that session's terminal. The terminal's lock is not held.
@inline(never) public func signalForeground(
    of session: borrowing Ref<Session>, terminal number: UInt64, _ info: SignalInfo, _ context: inout Sleepable
) {
    processTree.value.withLock(&context) { tree, spinning in
        if terminalNumber(session, &tree) != number { return }
        let group = session.object.terminal.withValue(&tree) { $0.foreground?.share() }
        guard let group else { return }
        tree.signalAll(of: GroupRef(group, &tree), info, &spinning)
    }
}

/// Exit's step 8, of a process that leads a session (stock's `killjobc`): its terminal's
/// foreground group gets `SIGHUP`, and the session lets the terminal go. `hangUp` is told
/// its number, to let go of the session and to end its open files. Before the step that
/// takes the session's leader away.
@inline(never) public func sessionLeaderExits(
    _ process: borrowing Ref<Process>, _ context: inout Sleepable, hangUp: (UInt64, inout Spinning) -> Void
) {
    processTree.value.withLock(&context) { tree, spinning in
        if !tree.isSessionLeader(ProcessRef(process, &tree)) { return }
        guard let found = standing(process, &tree) else { return }
        let number = terminalNumber(found.session, &tree)
        if number == 0 { return }
        let group = found.session.object.terminal.withValue(&tree) { $0.foreground?.share() }
        if let group { tree.signalAll(of: GroupRef(group, &tree), SignalInfo(.hangup, .kernel), &spinning) }
        clear(found.session, &tree)
        hangUp(number, &spinning)
    }
}
