// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// Groups and sessions, and signals to one process, a group and all: stock's `sys_setsid`,
// `sys_setpgid`, `kern_kill` and `killpg1`. All under the tree's lock, against the same world
// as TreeSteps.swift, and with stock's errnos in stock's order.

extension TreeFamily where Self: ~Copyable {
    /// Moves a member to another group: stock's `doenterpgrp`. With `isNew` the group has no
    /// member yet.
    @inline(never) private mutating func move(
        _ member: Member, to group: GroupName, isNew: Bool, _ spinning: inout Spinning
    ) {
        guard let old = self.group(of: member) else { preconditionFailure("a process without a group moves") }
        let parent = withLinks(member) { $0.jobParent }
        // The last one that kept the old group from being orphaned: it is, before it goes.
        if let parent, isJobParent(parent, of: old), withGroup(old, { $0.parentsOutside }) == 1 {
            orphan(old, &spinning)
        }
        stopCounting(member)
        if isNew { addGroup(group) }
        leaveGroup(member)
        joinGroup(member, group)
        countAgain(member)
        countJobChildren(of: member)
        if let parent, isJobParent(parent, of: group) { withGroup(group) { $0.isOrphaned = false } }
    }

    /// Whether `member` is the leader of its session.
    public mutating func isSessionLeader(_ member: Member) -> Bool {
        guard let group = group(of: member) else { return false }
        let session = session(of: group)
        return withSession(session) { $0.leader == member }
    }

    /// `setsid`. `group` is a new one with the member's number, in the new session `session`.
    /// `EPERM` for a group's leader, or when a group has that number.
    public mutating func startSession(
        _ member: Member, _ group: GroupName, _ session: SessionName, _ spinning: inout Spinning
    ) throws(Errno) {
        let number = number(of: member)
        guard let own = self.group(of: member) else { throw .EPERM }
        if self.number(ofGroup: own) == number || self.group(numbered: number) != nil { throw .EPERM }
        withIds { $0.mark(.session, number) }
        withSession(session) { $0.leader = member }
        move(member, to: group, isNew: true, &spinning)
    }

    /// What `setpgid` asks of a process that is not the caller: its own child, which has not
    /// left the session and has not called `execve`.
    public mutating func childToMove(
        _ number: Int32, by caller: Member, _ spinning: inout Spinning
    ) throws(Errno) -> Member {
        // Stock's `pfind`: not a zombie.
        guard number > 0, let target = process(numbered: number), stage(of: target) != .zombie else { throw .ESRCH }
        // Stock's `inferior`: the caller is one of the real parents above it.
        var at = target
        while at != caller {
            guard let above = withLinks(at, { $0.realParent }) else { throw .ESRCH }
            at = above
        }
        if let hidden = hidden(target, from: caller, &spinning) { throw hidden }
        guard let theirs = group(of: target), let ours = group(of: caller),
              session(of: theirs) == session(of: ours) else { throw .EPERM }
        if hasExecuted(target, &spinning) { throw .EACCES }
        return target
    }

    /// The rest of `setpgid`, for `target`, which is the caller or one that `childToMove`
    /// gave. `wanted` is above 0. `new` is a group with the number of `target`, in the
    /// caller's session, for when there is none with `wanted`. `EPERM`.
    public mutating func setGroup(
        of target: Member, to wanted: Int32, by caller: Member, new: GroupName, _ spinning: inout Spinning
    ) throws(Errno) {
        if isSessionLeader(target) { throw .EPERM }
        guard let ours = group(of: caller), let theirs = group(of: target) else { throw .EPERM }
        guard let group = group(numbered: wanted) else {
            if wanted != number(of: target) { throw .EPERM }
            move(target, to: new, isNew: true, &spinning)
            return
        }
        if group == theirs { return }
        // Stock asserts the second of these.
        if session(of: group) != session(of: ours) || session(of: group) != session(of: theirs) { throw .EPERM }
        move(target, to: group, isNew: false, &spinning)
    }

    /// The tree's part of `tcsetpgrp`: the group, which is in the caller's session. `EPERM`.
    /// That the terminal is the caller's, the terminal says.
    public mutating func foregroundGroup(_ number: Int32, for caller: Member) throws(Errno) -> GroupName {
        guard let group = group(numbered: number), let own = self.group(of: caller),
              session(of: group) == session(of: own) else { throw .EPERM }
        return group
    }

    // MARK: kill

    /// A signal from the kernel, or the terminal, to all of a group.
    public mutating func signalAll(of group: GroupName, _ info: SignalInfo, _ spinning: inout Spinning) {
        var at = withGroup(group) { $0.firstMember }
        while let member = at {
            sendToMember(info, member, &spinning)
            at = withLinks(member) { $0.nextMember }
        }
    }

    /// Stock's `kern_kill` after the capability check. `number` 0 asks only for permission.
    public mutating func kill(
        _ pid: Int32, number: Int32, by caller: Member, _ spinning: inout Spinning
    ) throws(Errno) {
        if number < 0 || number > Signal.last { throw .EINVAL }
        let signal = Signal(number)
        var info = SignalInfo(signal ?? .hangup, .user)
        info.process = self.number(of: caller)
        info.user = users(of: caller, &spinning).real
        if pid > 0 {
            guard let target = process(numbered: pid) else { throw .ESRCH }
            if let refused = refusal(of: signal, by: caller, to: target, &spinning) { throw refused }
            if signal != nil { send(info, to: target, &spinning) }
            return
        }
        var tally = Tally()
        if pid == -1 {
            var at = firstProcess()
            while let member = at {
                // Stock's `allproc` has no zombies. The caller is left out.
                if member != caller && stage(of: member) != .zombie {
                    signalOne(member, signal, info, by: caller, &tally, &spinning)
                }
                at = process(after: member)
            }
        } else {
            let group: GroupName?
            if pid == 0 {
                group = self.group(of: caller)
            } else {
                group = self.group(numbered: 0 &- pid)
            }
            guard let group else { throw .ESRCH }
            var at = withGroup(group) { $0.firstMember }
            while let member = at {
                signalOne(member, signal, info, by: caller, &tally, &spinning)
                at = withLinks(member) { $0.nextMember }
            }
        }
        if let error = tally.error { throw error }
        if !tally.isSent { throw tally.isFound ? .EPERM : .ESRCH }
    }

    /// Stock's `killpg1_sendsig`.
    private mutating func signalOne(
        _ member: Member, _ signal: Signal?, _ info: SignalInfo, by caller: Member, _ tally: inout Tally,
        _ spinning: inout Spinning
    ) {
        // Neither the kernel nor `init` is reached so.
        if number(of: member) <= 1 { return }
        let refused = refusal(of: signal, by: caller, to: member, &spinning)
        if refused != .ESRCH { tally.isFound = true }
        if let refused {
            if refused != .ESRCH && refused != .EPERM && tally.error == nil { tally.error = refused }
            return
        }
        tally.isSent = true
        if signal != nil { sendToMember(info, member, &spinning) }
    }
}

/// What `killpg1` found.
private struct Tally {
    var isFound = false, isSent = false
    var error: Errno? = nil
}
