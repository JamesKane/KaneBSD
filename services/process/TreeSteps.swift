// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// What changes the tree: fork's commit, exit, collection, reapers and debuggers, and with
// them the chains, the reaper subtrees and which groups are orphaned
// (docs/lld/process-lifecycle.md). Stock's `do_fork`, `exit1`, `proc_reparent`,
// `reaper_abandon_children`, `proc_reap` and `fixjobc_*`. All of it runs under the tree's
// lock, allocates nothing and cannot fail. Written against a world, so that the host's tests
// and the model checker run these steps. The kernel's world is `ProcessTree`.

/// The processes, groups and sessions that the tree's lock guards, and through it each
/// process's lock. Never two of those at once.
public protocol TreeFamily: ~Copyable {
    associatedtype Member: Equatable & BitwiseCopyable
    associatedtype GroupName: Equatable & BitwiseCopyable
    associatedtype SessionName: Equatable & BitwiseCopyable

    mutating func withLinks<R>(_ member: Member, _ body: (inout TreeLinks<Member, GroupName>) -> R) -> R
    mutating func withGroup<R>(_ group: GroupName, _ body: (inout GroupLinks<Member, GroupName>) -> R) -> R
    mutating func withSession<R>(_ session: SessionName, _ body: (inout SessionLinks<Member>) -> R) -> R
    /// The group's last member is leaving: a terminal no longer has it in the foreground.
    mutating func forgetForeground(_ group: GroupName, of session: SessionName)
    mutating func withIds<R>(_ body: (inout ProcessIds<Member, GroupName>) -> R) -> R

    mutating func number(of member: Member) -> Int32
    mutating func number(ofGroup group: GroupName) -> Int32
    mutating func number(ofSession session: SessionName) -> Int32
    mutating func session(of group: GroupName) -> SessionName
    /// Nil once it is collected.
    mutating func group(of member: Member) -> GroupName?
    mutating func setGroup(_ group: GroupName?, of member: Member)
    /// All processes, zombies too.
    mutating func firstProcess() -> Member?
    mutating func process(after member: Member) -> Member?

    mutating func stage(of member: Member) -> ProcessStage
    /// Takes the process's lock.
    mutating func advance(_ member: Member, to stage: ProcessStage, _ spinning: inout Spinning)
    mutating func setEnded(_ member: Member, _ ended: Ended)
    mutating func ended(of member: Member) -> Ended?
    mutating func childrensUsage(of member: Member) -> ResourceUsage
    mutating func addChildrensUsage(_ usage: ResourceUsage, to member: Member)
    /// The tree lets go of a process that it has taken out of everything.
    mutating func forget(_ member: Member)

    // With the process's lock, each for itself.
    /// Stock's `PS_NOCLDWAIT | PS_CLDSIGIGN`.
    mutating func ignoresChildren(_ member: Member, _ spinning: inout Spinning) -> Bool
    /// If it borrows its parent's memory: not any more, and the parent is woken.
    mutating func endBorrowing(_ member: Member, _ spinning: inout Spinning)
    /// Stock's `P_STOPPED_SIG`.
    mutating func isStoppedBySignal(_ member: Member, _ spinning: inout Spinning) -> Bool
    /// The signal of a stop that is complete and that `wait` has not reported. With `consume`
    /// it now has.
    mutating func takeStopReport(_ member: Member, consume: Bool, _ spinning: inout Spinning) -> Signal?
    mutating func takeContinuedReport(_ member: Member, consume: Bool, _ spinning: inout Spinning) -> Bool
    /// Its effective user and group, and its real user.
    mutating func users(of member: Member, _ spinning: inout Spinning) -> (user: UInt32, group: UInt32, real: UInt32)
    mutating func groupSignals(of member: Member, _ spinning: inout Spinning) -> UInt64
    mutating func countGroupSignal(_ member: Member, _ spinning: inout Spinning)
    /// Whether `caller` may send `signal`, nil for none, to `target`: `EPERM`, `ESRCH`.
    mutating func refusal(
        of signal: Signal?, by caller: Member, to target: Member, _ spinning: inout Spinning
    ) -> Errno?
    /// Stock's `p_cansee`, which `setpgid`, `getpgid` and `getsid` ask.
    mutating func hidden(_ target: Member, from caller: Member, _ spinning: inout Spinning) -> Errno?
    /// Stock's `P_EXEC`.
    mutating func hasExecuted(_ member: Member, _ spinning: inout Spinning) -> Bool

    // Signals. `SignalFamily` has all but the first and the last.
    mutating func send(_ info: SignalInfo, to member: Member, _ spinning: inout Spinning)
    mutating func moveChildSignal(_ child: Member, to next: Member, _ spinning: inout Spinning)
    mutating func withdrawChildSignal(_ child: Member, _ spinning: inout Spinning)
    mutating func tellOfExit(_ child: Member, _ code: SignalInfo.Code, status: Int32, _ spinning: inout Spinning)
    mutating func wakeWaiters(of member: Member, _ spinning: inout Spinning)

    // Requirements, so that a model can plant a bug in one. The default is `tellOfZombie`.
    /// A zombie has a new parent, which is told.
    mutating func announceZombie(_ child: Member, _ spinning: inout Spinning)
}

// MARK: The lists

extension TreeFamily where Self: ~Copyable {
    /// For a world without terminals.
    public mutating func forgetForeground(_ group: GroupName, of session: SessionName) {}
}

extension TreeFamily where Self: ~Copyable {
    public mutating func parentOf(_ member: Member) -> Member? { withLinks(member) { $0.parent } }

    private mutating func linkChild(_ child: Member, of parent: Member) {
        let next = withLinks(parent) { links in
            let was = links.firstChild
            links.firstChild = child
            return was
        }
        withLinks(child) { (links) -> Void in
            links.nextSibling = next
            links.previousSibling = nil
        }
        if let next { withLinks(next) { $0.previousSibling = child } }
    }

    private mutating func unlinkChild(_ child: Member, of parent: Member) {
        let (previous, next) = withLinks(child) { ($0.previousSibling, $0.nextSibling) }
        if let previous {
            withLinks(previous) { $0.nextSibling = next }
        } else {
            withLinks(parent) { $0.firstChild = next }
        }
        if let next { withLinks(next) { $0.previousSibling = previous } }
    }

    private mutating func linkOrphan(_ child: Member, of parent: Member) {
        let next = withLinks(parent) { links in
            let was = links.firstOrphan
            links.firstOrphan = child
            return was
        }
        withLinks(child) { (links) -> Void in
            links.orphanOf = parent
            links.nextOrphan = next
            links.previousOrphan = nil
        }
        if let next { withLinks(next) { $0.previousOrphan = child } }
    }

    private mutating func unlinkOrphan(_ child: Member) {
        let (parent, previous, next) = withLinks(child) { ($0.orphanOf, $0.previousOrphan, $0.nextOrphan) }
        guard let parent else { return }
        if let previous {
            withLinks(previous) { $0.nextOrphan = next }
        } else {
            withLinks(parent) { $0.firstOrphan = next }
        }
        if let next { withLinks(next) { $0.previousOrphan = previous } }
        withLinks(child) { $0.orphanOf = nil }
    }

    private mutating func linkReapee(_ child: Member, of reaper: Member) {
        let next = withLinks(reaper) { links in
            let was = links.firstReapee
            links.firstReapee = child
            return was
        }
        let subtree = withLinks(child) { links in
            links.reaper = reaper
            links.nextReapee = next
            links.previousReapee = nil
            return links.subtree
        }
        if let next { withLinks(next) { $0.previousReapee = child } }
        withIds { $0.joinSubtree(subtree) }
    }

    private mutating func unlinkReapee(_ child: Member) {
        let (reaper, previous, next, subtree) = withLinks(child) {
            ($0.reaper, $0.previousReapee, $0.nextReapee, $0.subtree)
        }
        guard let reaper else { return }
        if let previous {
            withLinks(previous) { $0.nextReapee = next }
        } else {
            withLinks(reaper) { $0.firstReapee = next }
        }
        if let next { withLinks(next) { $0.previousReapee = previous } }
        withIds { $0.leaveSubtree(subtree) }
    }

    fileprivate mutating func linkJobChild(_ child: Member, of parent: Member) {
        let next = withLinks(parent) { links in
            let was = links.firstJobChild
            links.firstJobChild = child
            return was
        }
        withLinks(child) { (links) -> Void in
            links.jobParent = parent
            links.nextJobChild = next
            links.previousJobChild = nil
        }
        if let next { withLinks(next) { $0.previousJobChild = child } }
    }

    fileprivate mutating func unlinkJobChild(_ child: Member) {
        let (parent, previous, next) = withLinks(child) { ($0.jobParent, $0.previousJobChild, $0.nextJobChild) }
        guard let parent else { return }
        if let previous {
            withLinks(previous) { $0.nextJobChild = next }
        } else {
            withLinks(parent) { $0.firstJobChild = next }
        }
        if let next { withLinks(next) { $0.previousJobChild = previous } }
        withLinks(child) { $0.jobParent = nil }
    }

    // MARK: Finding by number

    /// Also a zombie: stock's `pfind_any`.
    public mutating func process(numbered number: Int32) -> Member? {
        var at = withIds { $0.firstProcess(at: number) }
        while let member = at {
            if self.number(of: member) == number { return member }
            at = withLinks(member) { $0.nextWithId }
        }
        return nil
    }

    public mutating func group(numbered number: Int32) -> GroupName? {
        var at = withIds { $0.firstGroup(at: number) }
        while let group = at {
            if self.number(ofGroup: group) == number { return group }
            at = withGroup(group) { $0.nextWithId }
        }
        return nil
    }

    private mutating func addToIds(_ member: Member) {
        let number = number(of: member)
        let next = withIds { ids in
            let was = ids.firstProcess(at: number)
            ids.setFirstProcess(member, at: number)
            return was
        }
        withLinks(member) { $0.nextWithId = next }
    }

    private mutating func removeFromIds(_ member: Member) {
        let number = number(of: member)
        let next = withLinks(member) { $0.nextWithId }
        var at = withIds { $0.firstProcess(at: number) }
        if at == member {
            withIds { $0.setFirstProcess(next, at: number) }
            return
        }
        while let before = at {
            at = withLinks(before) { $0.nextWithId }
            if at == member {
                withLinks(before) { $0.nextWithId = next }
                return
            }
        }
        preconditionFailure("a process is not where its number says")
    }

    private mutating func removeGroupFromIds(_ group: GroupName) {
        let number = number(ofGroup: group)
        let next = withGroup(group) { $0.nextWithId }
        var at = withIds { $0.firstGroup(at: number) }
        if at == group {
            withIds { $0.setFirstGroup(next, at: number) }
            return
        }
        while let before = at {
            at = withGroup(before) { $0.nextWithId }
            if at == group {
                withGroup(before) { $0.nextWithId = next }
                return
            }
        }
        preconditionFailure("a group is not where its number says")
    }

    // MARK: Groups

    /// A group that is new: it has no member yet, and its number's mark is set here.
    mutating func addGroup(_ group: GroupName) {
        let number = number(ofGroup: group)
        let next = withIds { ids in
            ids.mark(.group, number)
            let was = ids.firstGroup(at: number)
            ids.setFirstGroup(group, at: number)
            return was
        }
        withGroup(group) { $0.nextWithId = next }
        let session = session(of: group)
        withSession(session) { $0.groups += 1 }
    }

    mutating func joinGroup(_ member: Member, _ group: GroupName) {
        let next = withGroup(group) { links in
            let was = links.firstMember
            links.firstMember = member
            links.count += 1
            return was
        }
        withLinks(member) { (links) -> Void in
            links.nextMember = next
            links.previousMember = nil
        }
        if let next { withLinks(next) { $0.previousMember = member } }
        setGroup(group, of: member)
    }

    /// The mark of a group goes with its last member, and the session's with its last group.
    mutating func leaveGroup(_ member: Member) {
        guard let group = group(of: member) else { return }
        let (previous, next) = withLinks(member) { ($0.previousMember, $0.nextMember) }
        if let previous {
            withLinks(previous) { $0.nextMember = next }
        } else {
            withGroup(group) { $0.firstMember = next }
        }
        if let next { withLinks(next) { $0.previousMember = previous } }
        let isEmpty = withGroup(group) { links in
            links.count -= 1
            return links.count == 0
        }
        if isEmpty {
            removeGroupFromIds(group)
            let number = number(ofGroup: group)
            withIds { $0.clear(.group, number) }
            let session = session(of: group)
            forgetForeground(group, of: session)
            let isLast = withSession(session) { links in
                links.groups -= 1
                return links.groups == 0
            }
            if isLast {
                let number = self.number(ofSession: session)
                withIds { $0.clear(.session, number) }
            }
        }
        setGroup(nil, of: member)
    }

    // MARK: Which groups are orphaned

    /// Stock's `isjobproc`: a parent in another group of the same session.
    public mutating func isJobParent(_ parent: Member, of group: GroupName) -> Bool {
        guard let its = self.group(of: parent), its != group else { return false }
        return session(of: its) == session(of: group)
    }

    /// Brings the member's share of its group's `parentsOutside` up to date.
    mutating func countAgain(_ member: Member) {
        let (parent, counted, exited) = withLinks(member) { ($0.jobParent, $0.countsOutside, $0.hasExited) }
        guard let group = group(of: member) else { return }
        var counts = false
        if let parent, !exited { counts = isJobParent(parent, of: group) }
        if counts == counted { return }
        withLinks(member) { $0.countsOutside = counts }
        withGroup(group) { $0.parentsOutside += counts ? 1 : -1 }
    }

    /// Takes the member's share out, before its group changes.
    mutating func stopCounting(_ member: Member) {
        guard let group = group(of: member) else { return }
        let counted = withLinks(member) { links in
            let was = links.countsOutside
            links.countsOutside = false
            return was
        }
        if counted { withGroup(group) { $0.parentsOutside -= 1 } }
    }

    /// Stock's `jobc_parent`.
    private mutating func standIn(for member: Member) -> Member? {
        let (real, exited) = withLinks(member) { ($0.realParent, $0.hasExited) }
        guard !exited, var at = real else { return nil }
        let (above, gone) = withLinks(at) { ($0.parent, $0.hasExited) }
        if above == nil || !gone { return at }
        while true {
            let reaper = withLinks(at) { $0.reaper }
            guard let reaper, reaper != at else { return at }
            at = reaper
            if !withLinks(at, { $0.hasExited }) { return at }
        }
    }

    /// After its real parent, or a reaper on the way to its stand-in, has changed.
    mutating func findJobParent(_ member: Member) {
        let parent = standIn(for: member)
        if parent != withLinks(member, { $0.jobParent }) {
            unlinkJobChild(member)
            if let parent { linkJobChild(member, of: parent) }
        }
        countAgain(member)
    }

    /// After the group or the session of `member` has changed.
    mutating func countJobChildren(of member: Member) {
        var at = withLinks(member) { $0.firstJobChild }
        while let child = at {
            countAgain(child)
            at = withLinks(child) { $0.nextJobChild }
        }
    }

    /// Stock's `orphanpg`: the group is orphaned now, and if a member of it is stopped, all of
    /// it gets `SIGHUP` and then `SIGCONT`.
    @inline(never) mutating func orphan(_ group: GroupName, _ spinning: inout Spinning) {
        withGroup(group) { $0.isOrphaned = true }
        var at = withGroup(group) { $0.firstMember }
        while let member = at {
            if isStoppedBySignal(member, &spinning) { break }
            at = withLinks(member) { $0.nextMember }
        }
        if at == nil { return }
        at = withGroup(group) { $0.firstMember }
        while let member = at {
            sendToMember(SignalInfo(.hangup, .kernel), member, &spinning)
            sendToMember(SignalInfo(.resume, .kernel), member, &spinning)
            at = withLinks(member) { $0.nextMember }
        }
    }

    /// One of a signal to a group. **It is counted after it is pending**: fork notes the count
    /// and then looks, so it finds the signal or a count that has changed.
    mutating func sendToMember(_ info: SignalInfo, _ member: Member, _ spinning: inout Spinning) {
        send(info, to: member, &spinning)
        countGroupSignal(member, &spinning)
    }

    // MARK: Fork

    /// Process 0, which the kernel is: a session and a group of its own, and its own reaper.
    public mutating func enterFirst(_ member: Member, _ group: GroupName, _ spinning: inout Spinning) {
        let number = number(of: member)
        let session = session(of: group)
        withIds { ids in
            ids.mark(.process, number)
            ids.mark(.session, number)
        }
        withLinks(member) { links in
            links.reaper = member
            links.isReaper = true
        }
        addGroup(group)
        withSession(session) { $0.leader = member }
        joinGroup(member, group)
        addToIds(member)
        advance(member, to: .alive, &spinning)
    }

    /// Fork's commit: the child of `parent`, in its group and session, and *alive*. Its number
    /// is reserved. Its `SIGCHLD` record is under the parent's lock. With `noWait`, stock's
    /// `RFNOWAIT`, it is the reaper's child at once.
    public mutating func enterChild(_ child: Member, of parent: Member, noWait: Bool, _ spinning: inout Spinning) {
        let (itsReaper, isReaper, subtree) = withLinks(parent) { ($0.reaper, $0.isReaper, $0.subtree) }
        let number = number(of: child), parentNumber = self.number(of: parent)
        guard let group = group(of: parent) else { preconditionFailure("a process without a group forks") }
        var reaper = parent
        if noWait || !isReaper {
            guard let itsReaper else { preconditionFailure("a process has no reaper") }
            reaper = itsReaper
        }
        var its = parent
        if noWait {
            its = reaper
            // The record is the forker's so far.
            withLinks(child) { $0.parent = parent }
            moveChildSignal(child, to: reaper, &spinning)
        }
        withLinks(child) { links in
            links.parent = its
            links.realParent = its
            links.subtree = reaper == parent && parentNumber != 1 ? number : subtree
        }
        linkChild(child, of: its)
        linkReapee(child, of: reaper)
        joinGroup(child, group)
        addToIds(child)
        findJobParent(child)
        advance(child, to: .alive, &spinning)
    }

    /// Fork's look at its parent before it looks for signals: the count that
    /// `commitChild` compares.
    public mutating func signalsNoted(by parent: Member, _ spinning: inout Spinning) -> UInt64 {
        groupSignals(of: parent, &spinning)
    }

    /// False when a signal to the parent's group has arrived since `noted`: fork undoes all
    /// and restarts.
    public mutating func commitChild(
        _ child: Member, of parent: Member, noted: UInt64, noWait: Bool, _ spinning: inout Spinning
    ) -> Bool {
        if groupSignals(of: parent, &spinning) != noted { return false }
        enterChild(child, of: parent, noWait: noWait, &spinning)
        return true
    }

    // MARK: Parents

    /// Stock's `proc_reparent`. With `asRealParent` the child is now the new one's own.
    mutating func reparent(_ child: Member, to next: Member, asRealParent: Bool, _ spinning: inout Spinning) {
        let (parent, real, debugger) = withLinks(child) { ($0.parent, $0.realParent, $0.debugger) }
        guard let parent, parent != next else { return }
        moveChildSignal(child, to: next, &spinning)
        unlinkChild(child, of: parent)
        linkChild(child, of: next)
        unlinkOrphan(child)
        if debugger != nil && real != next { linkOrphan(child, of: parent) }
        withLinks(child) { links in
            links.parent = next
            if asRealParent { links.realParent = next }
        }
        findJobParent(child)
    }

    public mutating func tellOfZombie(_ child: Member, _ spinning: inout Spinning) {
        guard let ended = ended(of: child) else { preconditionFailure("a zombie has no status") }
        tellOfExit(child, ended.status.code, status: ended.status.value, &spinning)
    }

    public mutating func announceZombie(_ child: Member, _ spinning: inout Spinning) {
        tellOfZombie(child, &spinning)
    }

    // MARK: Exit

    /// Step 8 of exit, for a process that is *exiting* and has given back all that it had. It
    /// is a zombie afterwards, and its parent, or its reaper, has been told.
    public mutating func leaveAsZombie(
        _ member: Member, status: ExitStatus, usage: ResourceUsage, _ spinning: inout Spinning
    ) {
        precondition(stage(of: member) == .exiting, "a process ends that does not exit")
        precondition(number(of: member) > 1, "init has exited")
        endSessionLead(member)
        leaveJobControl(member, &spinning)
        giveChildrenAway(member, &spinning)
        giveOrphansAway(member)
        let children = childrensUsage(of: member)
        setEnded(member, Ended(status: status, own: usage, children: children))
        withLinks(member) { $0.debugger = nil }
        advance(member, to: .zombie, &spinning)
        endBorrowing(member, &spinning)
        tellParentOfEnd(member, status, &spinning)
    }

    private mutating func endSessionLead(_ member: Member) {
        guard let group = group(of: member) else { return }
        let session = session(of: group)
        withSession(session) { links in
            if links.leader == member { links.leader = nil }
        }
    }

    /// Stock's `fixjobc_kill`, before the children get other parents.
    @inline(never) private mutating func leaveJobControl(_ member: Member, _ spinning: inout Spinning) {
        guard let own = group(of: member) else { preconditionFailure("a process exits without a group") }
        let parent = withLinks(member) { $0.jobParent }
        withLinks(member) { $0.hasExited = true }
        unlinkJobChild(member)
        countAgain(member)
        // Those for which it was the parent, or stood in, get another stand-in.
        while let child = withLinks(member, { $0.firstJobChild }) {
            findJobParent(child)
            precondition(withLinks(child, { $0.jobParent }) != member, "a process stands in after its exit")
        }
        if let parent, isJobParent(parent, of: own), withGroup(own, { $0.parentsOutside }) == 0 {
            orphan(own, &spinning)
        }
        var at = withLinks(member) { $0.firstChild }
        while let child = at {
            let (real, next) = withLinks(child) { ($0.realParent, $0.nextSibling) }
            if let group = group(of: child) {
                if withGroup(group, { $0.parentsOutside }) != 0 {
                    withGroup(group) { $0.isOrphaned = false }
                } else if real == member && isJobParent(member, of: group) {
                    orphan(group, &spinning)
                }
            }
            at = next
        }
        at = withLinks(member) { $0.firstOrphan }
        while let child = at {
            if let group = group(of: child) {
                if withGroup(group, { $0.parentsOutside }) != 0 {
                    withGroup(group) { $0.isOrphaned = false }
                } else if isJobParent(member, of: group) {
                    orphan(group, &spinning)
                }
            }
            at = withLinks(child) { $0.nextOrphan }
        }
    }

    /// Its children go to their reapers, which for a reaper's own is itself. Traced ones are
    /// killed, and go back to their real parents.
    @inline(never) private mutating func giveChildrenAway(_ member: Member, _ spinning: inout Spinning) {
        var at = withLinks(member) { $0.firstChild }
        while let child = at {
            let (next, debugger, real, reaper) = withLinks(child) {
                ($0.nextSibling, $0.debugger, $0.realParent, $0.reaper)
            }
            guard let reaper else { preconditionFailure("a process has no reaper") }
            if debugger == nil {
                reparent(child, to: reaper, asRealParent: true, &spinning)
                if reaper != member && stage(of: child) == .zombie { announceZombie(child, &spinning) }
            } else {
                withLinks(child) { $0.debugger = nil }
                var next = reaper
                if let real, real != member { next = real }
                reparent(child, to: next, asRealParent: true, &spinning)
                send(SignalInfo(.kill, .kernel), to: child, &spinning)
            }
            at = next
        }
    }

    /// Those that others debug have the reaper as their real parent from now.
    private mutating func giveOrphansAway(_ member: Member) {
        while let child = withLinks(member, { $0.firstOrphan }) {
            unlinkOrphan(child)
            withLinks(child) { $0.realParent = $0.reaper }
            findJobParent(child)
        }
    }

    /// Stock's end of `exit1`: a parent that ignores `SIGCHLD` leaves the zombie to the
    /// reaper.
    @inline(never) private mutating func tellParentOfEnd(
        _ member: Member, _ status: ExitStatus, _ spinning: inout Spinning
    ) {
        let (parent, reaper) = withLinks(member) { ($0.parent, $0.reaper) }
        guard let parent, let reaper else { preconditionFailure("process 0 exits") }
        if ignoresChildren(parent, &spinning) {
            reparent(member, to: reaper, asRealParent: true, &spinning)
            // So that it finds `ECHILD`.
            wakeWaiters(of: parent, &spinning)
        }
        tellOfExit(member, status.code, status: status.value, &spinning)
    }

    // MARK: Collection

    /// `wait` has found the zombie `child` and will keep its status. A debugger only gives it
    /// back to its real parent. Else it leaves the tree here, and is nobody else's.
    public mutating func collect(_ child: Member, _ spinning: inout Spinning) {
        precondition(stage(of: child) == .zombie, "a process is collected that is no zombie")
        let (parent, real) = withLinks(child) { ($0.parent, $0.realParent) }
        guard let parent, let real else { preconditionFailure("process 0 is collected") }
        if parent != real {
            reparent(child, to: real, asRealParent: false, &spinning)
            announceZombie(child, &spinning)
            return
        }
        withdrawChildSignal(child, &spinning)
        guard let ended = ended(of: child) else { preconditionFailure("a zombie has no status") }
        var usage = ended.own
        usage.add(ended.children)
        addChildrensUsage(usage, to: parent)
        unlinkChild(child, of: parent)
        handReapees(of: child, isCollected: true, &spinning)
        precondition(withLinks(child) { $0.firstChild == nil && $0.firstOrphan == nil && $0.firstJobChild == nil },
                     "a process leaves the tree while somebody names it")
        unlinkReapee(child)
        unlinkOrphan(child)
        leaveGroup(child)
        removeFromIds(child)
        let number = number(of: child)
        withIds { $0.clear(.process, number) }
        advance(child, to: .gone, &spinning)
        forget(child)
    }

    // MARK: Reapers

    /// `procctl`'s `PROC_REAP_ACQUIRE`, which a process asks for itself. `EBUSY`.
    public mutating func acquireReaper(_ member: Member) throws(Errno) {
        if withLinks(member, { $0.isReaper }) { throw .EBUSY }
        withLinks(member) { $0.isReaper = true }
    }

    /// `PROC_REAP_RELEASE`. `EINVAL`.
    public mutating func releaseReaper(_ member: Member, _ spinning: inout Spinning) throws(Errno) {
        if number(of: member) == 1 || !withLinks(member, { $0.isReaper }) { throw .EINVAL }
        handReapees(of: member, isCollected: false, &spinning)
    }

    /// Stock's `reaper_abandon_children`: those that `member` reaps go to its own reaper.
    @inline(never) private mutating func handReapees(
        of member: Member, isCollected: Bool, _ spinning: inout Spinning
    ) {
        let (isReaper, above, subtree) = withLinks(member) { ($0.isReaper, $0.reaper, $0.subtree) }
        if !isReaper { return }
        guard let above, above != member else { preconditionFailure("the first reaper gives up") }
        var at = withLinks(member) { $0.firstReapee }
        while let child = at {
            let (next, parent, real, orphanOf) = withLinks(child) {
                ($0.nextReapee, $0.parent, $0.realParent, $0.orphanOf)
            }
            // At its debugger, and its real parent is `member` only as its reaper.
            let isAdopted = parent != member && real == member && (isCollected || orphanOf == nil)
            unlinkReapee(child)
            withLinks(child) { $0.subtree = subtree }
            linkReapee(child, of: above)
            if isCollected && parent == member {
                reparent(child, to: above, asRealParent: true, &spinning)
                // Else a reaper that already waits would not find it.
                if stage(of: child) == .zombie { announceZombie(child, &spinning) }
            } else if isAdopted {
                adopt(child)
            }
            at = next
        }
        withLinks(member) { $0.isReaper = false }
        // A stand-in may have been found by way of one of those.
        var job = withLinks(member) { $0.firstJobChild }
        while let child = job {
            job = withLinks(child) { $0.nextJobChild }
            findJobParent(child)
        }
    }

    /// Stock's `reaper_adopt`.
    private mutating func adopt(_ child: Member) {
        unlinkOrphan(child)
        let (reaper, parent, debugger) = withLinks(child) { links in
            links.realParent = links.reaper
            return (links.reaper, links.parent, links.debugger)
        }
        if let reaper, parent != reaper, debugger != nil { linkOrphan(child, of: reaper) }
        findJobParent(child)
    }

    // MARK: Debuggers

    /// The tree's part of `PT_ATTACH`. Who may, is the caller's affair.
    public mutating func attach(_ debugger: Member, to child: Member, _ spinning: inout Spinning) {
        precondition(withLinks(child) { $0.debugger == nil && !$0.hasExited }, "a process is traced twice")
        withLinks(child) { $0.debugger = debugger }
        reparent(child, to: debugger, asRealParent: false, &spinning)
    }

    /// The tree's part of `PT_DETACH`.
    public mutating func detach(_ child: Member, _ spinning: inout Spinning) {
        let real = withLinks(child) { links in
            links.debugger = nil
            return links.realParent
        }
        if let real { reparent(child, to: real, asRealParent: false, &spinning) }
    }
}
