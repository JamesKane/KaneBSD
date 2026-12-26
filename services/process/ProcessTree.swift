// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Synchronization

/// What the one lock of the tree guards: which processes, groups and sessions there are, their
/// ids, and through `inout` to it the links of each. The steps that change them are
/// `TreeFamily`'s.
public struct ProcessTree: CellGuard, ~Copyable {
    /// There is one tree, so all its cells have the same key.
    static var key: UInt64 { 0 }
    public var cellKey: UInt64 { Self.key }
    private static let isMade = Atomic<Bool>(false)

    /// All processes, newest first, zombies too. With `ProcessLinks.nextInTree` these are the
    /// tree's own references.
    public var first: Ref<Process>? = nil
    public var count = 0
    public var ids: ProcessIds<ProcessRef, GroupRef>
    /// The reference to the process that a collection has just taken out. Whoever collected
    /// takes it, and drops it after the lock.
    var collected: Ref<Process>? = nil
    /// Stock's `maxproc` (`Places.swift`).
    public var processLimit = ProcessTree.usualProcessLimit
    /// Children that fork is making, which are not linked yet.
    var making = 0
    /// The counts of those that fork made, by real user.
    var users: Ref<UserPlaces>? = nil

    /// `EBUSY` for a second one: a cell must not have two locks. `ENOMEM`.
    public init(idLimit: Int32 = 99999) throws(Errno) {
        // Relaxed: it only counts.
        guard Self.isMade.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { throw .EBUSY }
        do throws(Errno) {
            ids = try ProcessIds(limit: idLimit)
        } catch {
            Self.isMade.store(false, ordering: .relaxed)
            throw error
        }
    }
}

public let processTree = Late<SpinLock<ProcessTree>>()

/// Makes the tree, at boot.
public func startProcessTree(idLimit: Int32 = 99999) throws(Errno) {
    try processTree.start(SpinLock(ProcessTree(idLimit: idLimit), rank: .processTree))
}

public typealias GroupRef = GuardedRef<ProcessGroup, ProcessTree>
public typealias SessionRef = GuardedRef<Session, ProcessTree>

/// A process's place among the others.
public struct ProcessLinks: ~Copyable {
    public var tree = TreeLinks<ProcessRef, GroupRef>()
    /// Nil once it is collected.
    public var group: Ref<ProcessGroup>?
    public var nextInTree: Ref<Process>? = nil
    public var previousInTree: ProcessRef? = nil
    /// From *zombie* on.
    public var ended: Ended? = nil
    public var childrensUsage = ResourceUsage()
    public var claims = Claims.parent
    /// Under whose `RLIMIT_NPROC` it is counted. Nil for one that no fork made.
    var chargedUser: UInt32? = nil

    public init(parent: ProcessRef?, reaper: ProcessRef?, group: consuming Ref<ProcessGroup>?) {
        tree.parent = parent
        tree.realParent = parent
        tree.reaper = reaper
        self.group = group
    }

    public var parent: ProcessRef? {
        get { tree.parent }
        set { tree.parent = newValue }
    }
    public var firstChild: ProcessRef? {
        get { tree.firstChild }
        set { tree.firstChild = newValue }
    }
}

/// A process group. Its members' references keep the memory.
public struct ProcessGroup: Numbered, ~Copyable {
    public typealias Links = GroupLinks<ProcessRef, GroupRef>
    public let references = RefCount()
    public let id: Int32
    public let serial: UInt64
    public let session: Ref<Session>
    public let links = GuardedCell<Links, ProcessTree>(Links(), key: ProcessTree.key)
    private static let lastSerial = Atomic<UInt64>(0)
    public init(id: Int32, session: consuming Ref<Session>) {
        self.id = id
        // Relaxed: only that no two are the same matters.
        serial = Self.lastSerial.wrappingAdd(1, ordering: .relaxed).newValue
        self.session = session
    }
}

/// A session.
public struct Session: Numbered, ~Copyable {
    public typealias Links = SessionLinks<ProcessRef>
    public let references = RefCount()
    public let id: Int32
    public let serial: UInt64
    public let links = GuardedCell<Links, ProcessTree>(Links(), key: ProcessTree.key)
    /// Its controlling terminal (`Terminals.swift`).
    public let terminal = GuardedCell<SessionTerminal, ProcessTree>(SessionTerminal(), key: ProcessTree.key)
    /// `setlogin`'s: at most 32 bytes, and zeros.
    public let login = GuardedCell<InlineArray<33, UInt8>, ProcessTree>(
        InlineArray<33, UInt8>(repeating: 0), key: ProcessTree.key)
    private static let lastSerial = Atomic<UInt64>(0)
    public init(id: Int32) {
        self.id = id
        // Relaxed: only that no two are the same matters.
        serial = Self.lastSerial.wrappingAdd(1, ordering: .relaxed).newValue
    }
}

// MARK: The kernel's world

extension ProcessTree {
    /// First in the list of all, with the tree's reference.
    private mutating func link(_ process: consuming Ref<Process>) {
        let name = ProcessRef(process, &self)
        var next = first.take()
        if let at = next.take() {
            at.object.links.withValue(&self) { $0.previousInTree = name }
            next = consume at
        }
        process.object.links.withValue(&self) { $0.nextInTree = next.take() }
        first = consume process
        count += 1
    }

    /// Fork's step 4, and it gives the number back when it undoes.
    public mutating func reserveId(random: UInt32 = 0) throws(Errno) -> Int32 { try ids.reserve(random: random) }
    public mutating func releaseId(_ number: Int32) { ids.clear(.process, number) }

    /// Process 0, at boot: `group` is a new one with its number, in a new session.
    public mutating func enterFirstProcess(
        _ process: borrowing Ref<Process>, _ group: borrowing Ref<ProcessGroup>, _ spinning: inout Spinning
    ) {
        link(process.share())
        enterFirst(ProcessRef(process, &self), GroupRef(group, &self), &spinning)
    }

    /// Fork's commit. `noted` is what `signalsNoted` said before fork looked for signals: false
    /// when a signal to the parent's group has arrived since, and nothing is done. The child
    /// has its number from `reserveId`, and its `SIGCHLD` record is under the parent's lock.
    public mutating func commitFork(
        _ child: borrowing Ref<Process>, of parent: ProcessRef, noted: UInt64, noWait: Bool = false,
        _ spinning: inout Spinning
    ) -> Bool {
        if !commitChild(ProcessRef(child, &self), of: parent, noted: noted, noWait: noWait, &spinning) { return false }
        link(child.share())
        return true
    }

    /// Exit's step 2, under both locks: from now on it takes no signals, and those that are
    /// pending are thrown away, with the records of its children's `SIGCHLD`.
    public mutating func beginExit(_ member: ProcessRef, _ spinning: inout Spinning) {
        member.withObject(&self) { process, tree in
            process.state.withLock(&spinning) { state, _ in
                process.advance(to: .exiting, &tree, &state)
                state.flushSignals()
            }
        }
    }
}

extension ProcessTree: TreeFamily {
    public mutating func withLinks<R>(
        _ member: ProcessRef, _ body: (inout TreeLinks<ProcessRef, GroupRef>) -> R
    ) -> R {
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { body(&$0.tree) } }
    }

    public mutating func withGroup<R>(_ group: GroupRef, _ body: (inout ProcessGroup.Links) -> R) -> R {
        group.withObject(&self) { group, tree in group.links.withValue(&tree) { body(&$0) } }
    }

    public mutating func withSession<R>(_ session: SessionRef, _ body: (inout Session.Links) -> R) -> R {
        session.withObject(&self) { session, tree in session.links.withValue(&tree) { body(&$0) } }
    }

    public mutating func withIds<R>(_ body: (inout ProcessIds<ProcessRef, GroupRef>) -> R) -> R { body(&ids) }

    public mutating func forgetForeground(_ group: GroupRef, of session: SessionRef) {
        let serial = group.withObject(&self) { group, _ in group.serial }
        session.withObject(&self) { session, tree in
            session.terminal.withValue(&tree) { terminal in
                if terminal.foreground?.object.serial == serial { terminal.foreground = nil }
            }
        }
    }

    public mutating func number(ofGroup group: GroupRef) -> Int32 { group.withObject(&self) { group, _ in group.id } }

    public mutating func number(ofSession session: SessionRef) -> Int32 {
        session.withObject(&self) { session, _ in session.id }
    }

    public mutating func session(of group: GroupRef) -> SessionRef {
        let session = group.withObject(&self) { group, _ in group.session.share() }
        return SessionRef(session, &self)
    }

    public mutating func group(of member: ProcessRef) -> GroupRef? {
        let group = member.withObject(&self) { process, tree in
            process.links.withValue(&tree) { $0.group?.share() }
        }
        guard let group else { return nil }
        return GroupRef(group, &self)
    }

    public mutating func setGroup(_ group: GroupRef?, of member: ProcessRef) {
        var new: Ref<ProcessGroup>? = nil
        if let group { new = group.reference(&self) }
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { $0.group = new.take() } }
    }

    public mutating func firstProcess() -> ProcessRef? {
        guard let process = first?.share() else { return nil }
        return ProcessRef(process, &self)
    }

    public mutating func process(after member: ProcessRef) -> ProcessRef? {
        let next = member.withObject(&self) { process, tree in
            process.links.withValue(&tree) { $0.nextInTree?.share() }
        }
        guard let next else { return nil }
        return ProcessRef(next, &self)
    }

    public mutating func stage(of member: ProcessRef) -> ProcessStage {
        member.withObject(&self) { process, _ in process.stage }
    }

    public mutating func advance(_ member: ProcessRef, to stage: ProcessStage, _ spinning: inout Spinning) {
        member.withObject(&self) { process, tree in
            process.state.withLock(&spinning) { state, _ in process.advance(to: stage, &tree, &state) }
        }
    }

    public mutating func setEnded(_ member: ProcessRef, _ ended: Ended) {
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { $0.ended = ended } }
    }

    public mutating func ended(of member: ProcessRef) -> Ended? {
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { $0.ended } }
    }

    public mutating func childrensUsage(of member: ProcessRef) -> ResourceUsage {
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { $0.childrensUsage } }
    }

    public mutating func addChildrensUsage(_ usage: ResourceUsage, to member: ProcessRef) {
        member.withObject(&self) { process, tree in process.links.withValue(&tree) { $0.childrensUsage.add(usage) } }
    }

    public mutating func forget(_ member: ProcessRef) {
        var next: Ref<Process>? = nil
        var previous: ProcessRef? = nil
        var chargedUser: UInt32? = nil
        member.withObject(&self) { process, tree in
            process.links.withValue(&tree) { links in
                chargedUser = links.chargedUser
                links.chargedUser = nil
                next = links.nextInTree.take()
                previous = links.previousInTree
                links.previousInTree = nil
            }
        }
        if let at = next.take() {
            let before = previous
            at.object.links.withValue(&self) { $0.previousInTree = before }
            next = consume at
        }
        var mine: Ref<Process>? = next.take()
        if let previous {
            previous.withObject(&self) { process, tree in
                process.links.withValue(&tree) { swap(&$0.nextInTree, &mine) }
            }
        } else {
            swap(&first, &mine)
        }
        count -= 1
        if let chargedUser { giveUserPlaceBack(of: chargedUser) }
        precondition(collected == nil, "two processes are collected in one hold of the tree's lock")
        collected = mine.take()
    }

    public mutating func ignoresChildren(_ member: ProcessRef, _ spinning: inout Spinning) -> Bool {
        withSignals(of: member, &spinning) { _, state, _ in state.signals.actions.leavesNoZombies }
    }

    public mutating func endBorrowing(_ member: ProcessRef, _ spinning: inout Spinning) {
        member.withObject(&self) { process, _ in
            process.state.withLock(&spinning) { state, inner in
                if !state.isBorrowing { return }
                state.isBorrowing = false
                process.released.wakeAll(&state, &inner)
            }
        }
    }

    public mutating func isStoppedBySignal(_ member: ProcessRef, _ spinning: inout Spinning) -> Bool {
        withSignals(of: member, &spinning) { _, state, _ in state.isStopped }
    }

    public mutating func takeStopReport(_ member: ProcessRef, consume: Bool, _ spinning: inout Spinning) -> Signal? {
        withSignals(of: member, &spinning) { _, state, _ -> Signal? in
            guard let stop = state.stopped, !stop.isWaited, state.isHalted(countingEnding: true) else { return nil }
            if consume { state.stopped?.isWaited = true }
            return stop.signal
        }
    }

    public mutating func takeContinuedReport(_ member: ProcessRef, consume: Bool, _ spinning: inout Spinning) -> Bool {
        withSignals(of: member, &spinning) { _, state, _ in
            let is_ = state.isContinued
            if consume { state.isContinued = false }
            return is_
        }
    }

    public mutating func users(
        of member: ProcessRef, _ spinning: inout Spinning
    ) -> (user: UInt32, group: UInt32, real: UInt32) {
        withSignals(of: member, &spinning) { _, state, _ in
            (state.credential.object.user, state.credential.object.group, state.credential.object.realUser)
        }
    }

    public mutating func groupSignals(of member: ProcessRef, _ spinning: inout Spinning) -> UInt64 {
        withSignals(of: member, &spinning) { _, state, _ in state.groupSignals }
    }

    public mutating func countGroupSignal(_ member: ProcessRef, _ spinning: inout Spinning) {
        withSignals(of: member, &spinning) { _, state, _ in state.groupSignals &+= 1 }
    }

    /// What the rules see of `target`, and whose rights `caller` has.
    private mutating func asked<R>(
        _ target: ProcessRef, by caller: ProcessRef, _ spinning: inout Spinning,
        _ body: (borrowing Credential, borrowing OtherProcess) throws(Errno) -> R
    ) throws(Errno) -> R {
        var held: Ref<Credential>? = nil
        withSignals(of: caller, &spinning) { _, state, _ in held = state.credential.share() }
        guard let credential = held.take() else { panic("a process without a credential") }
        var isSameSession = false
        if let theirs = group(of: target), let ours = group(of: caller) {
            isSameSession = session(of: theirs) == session(of: ours)
        }
        var result: R? = nil
        var refused: Errno? = nil
        target.withObject(&self) { process, _ in
            process.state.withLock(&spinning) { state, _ in
                let other = OtherProcess(
                    identity: UInt(truncatingIfNeeded: process.serial), of: state.credential.object,
                    hasChangedIdentity: state.hasChangedIdentity, isSameSession: isSameSession,
                    isItself: target == caller)
                do throws(Errno) {
                    result = try body(credential.object, other)
                } catch {
                    refused = error
                }
            }
        }
        if let refused { throw refused }
        return result!
    }

    public mutating func refusal(
        of signal: Signal?, by caller: ProcessRef, to target: ProcessRef, _ spinning: inout Spinning
    ) -> Errno? {
        do throws(Errno) {
            try asked(target, by: caller, &spinning) { (credential, other) throws(Errno) in
                _ = try authorize(SendSignal(signal?.rawValue ?? 0), credential, on: other)
            }
            return nil
        } catch {
            return error
        }
    }

    /// Why `caller` may not change how `target` is scheduled, or nil.
    public mutating func unschedulable(
        _ target: ProcessRef, by caller: ProcessRef, _ spinning: inout Spinning
    ) -> Errno? {
        do throws(Errno) {
            try asked(target, by: caller, &spinning) { (credential, other) throws(Errno) in
                _ = try authorize(ScheduleProcess(), credential, on: other)
            }
            return nil
        } catch {
            return error
        }
    }

    public mutating func hidden(
        _ target: ProcessRef, from caller: ProcessRef, _ spinning: inout Spinning
    ) -> Errno? {
        do throws(Errno) {
            try asked(target, by: caller, &spinning) { (credential, other) throws(Errno) in
                _ = try authorize(SeeProcess(), credential, on: other)
            }
            return nil
        } catch {
            return error
        }
    }

    public mutating func hasExecuted(_ member: ProcessRef, _ spinning: inout Spinning) -> Bool {
        withSignals(of: member, &spinning) { _, state, _ in state.hasExecuted }
    }

    public mutating func send(_ info: SignalInfo, to member: ProcessRef, _ spinning: inout Spinning) {
        // A signal of a process to itself goes to the thread that sends it, if that does not
        // block it.
        let current = hasProgram() ? programs.value.withCurrent { $0.serial } ?? 0 : 0
        do throws(Errno) {
            try postSignal(info, to: member, current: current, &spinning)
        } catch {
            panic("a signal to a process is refused")
        }
    }
}
