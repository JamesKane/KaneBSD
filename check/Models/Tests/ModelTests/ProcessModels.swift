// SPDX-License-Identifier: BSD-2-Clause
//
// The steps of services/process that change and search the tree, which are the kernel's
// (TreeSteps.swift, GroupSteps.swift, WaitSteps.swift and SignalSteps.swift), with the order
// of fork's second step and of exit's (ForkSteps.swift and ExitSteps.swift): "A parent and a
// child that exit, a reaper that waits", "Two waiters, one zombie", "A signal to a group
// against a fork, and against a move to another group" and what `vfork`'s parent is woken by,
// of docs/lld/process-lifecycle.md.
//
// What the locks guard is words of the model. The table of ids is not: what it answers
// follows from those words.
import Check
import CheckedWorld
import Core
import KernelFoundation
import Processes
import Signals
import Testing

private enum Plant {
    case nothing
    /// PLANTED: the parent that was there under the tree's lock is told after it is let go.
    case toldOutside
    /// PLANTED: a zombie that gets a new parent is not announced to it.
    case notAnnounced
    /// PLANTED: the zombie is found under one hold of the lock and taken out under another.
    case takenLater
    /// PLANTED: fork looks for signals before it notes the count.
    case looksFirst
    /// PLANTED: the group counts the signals to it, not each member.
    case countedInGroup
    /// PLANTED: exit tells the parent, and wakes it, before the memory is given back.
    case memoryLast
    /// PLANTED: giving the memory back wakes the parent of `vfork`, as `execve` does.
    case wokenEarly
}

/// Sent to a group.
private let user = Signal.user1

private let processCount = 5, groupCount = 6, waiters = 2

/// A word that the model's setup fills before the model has it.
private final class Word {
    private var value: UInt64 = 0
    private var cell: Plain<UInt64>? = nil
    /// The model is over: what is left is read by no thread of it.
    var isOver = false
    func load() -> UInt64 {
        guard let cell else { return value }
        return isOver ? cell.value : cell.load()
    }
    func store(_ new: UInt64) {
        if let cell { cell.store(new) } else { value = new }
    }
    func give(to model: Model, _ name: String) { cell = model.plain(name, value) }
}

/// Small names, three or four bits each, in one word.
private struct Packer {
    var word: UInt64 = 0
    var at: UInt64 = 0
    mutating func put(_ value: UInt64, _ bits: UInt64) {
        precondition(value < 1 << bits && at + bits <= 64)
        word |= value << at
        at += bits
    }
    mutating func name(_ name: Int?) { put(name.map { UInt64($0) + 1 } ?? 0, 3) }
    mutating func take(_ bits: UInt64) -> UInt64 {
        defer { at += bits }
        return word >> at & ((1 << bits) - 1)
    }
    mutating func name() -> Int? {
        let value = take(3)
        return value == 0 ? nil : Int(value) - 1
    }
}

private typealias Links = TreeLinks<Int, Int>

private func pack(_ l: Links) -> (UInt64, UInt64) {
    var a = Packer(), b = Packer()
    for name in [l.parent, l.realParent, l.firstChild, l.nextSibling, l.previousSibling, l.debugger, l.firstOrphan,
                 l.nextOrphan, l.previousOrphan, l.orphanOf, l.reaper, l.firstReapee, l.nextReapee,
                 l.previousReapee, l.nextMember, l.previousMember, l.jobParent, l.firstJobChild, l.nextJobChild,
                 l.previousJobChild, l.nextWithId] {
        if a.at < 63 { a.name(name) } else { b.name(name) }
    }
    b.put(l.isReaper ? 1 : 0, 1)
    b.put(l.countsOutside ? 1 : 0, 1)
    b.put(l.hasExited ? 1 : 0, 1)
    b.put(UInt64(l.subtree), 16)
    return (a.word, b.word)
}

private func unpack(_ first: UInt64, _ second: UInt64) -> Links {
    var a = Packer(word: first), b = Packer(word: second)
    var names: [Int?] = []
    for _ in 0..<21 { names.append(a.name()) }
    var l = Links()
    (l.parent, l.realParent, l.firstChild, l.nextSibling, l.previousSibling) =
        (names[0], names[1], names[2], names[3], names[4])
    (l.debugger, l.firstOrphan, l.nextOrphan, l.previousOrphan, l.orphanOf) =
        (names[5], names[6], names[7], names[8], names[9])
    (l.reaper, l.firstReapee, l.nextReapee, l.previousReapee) = (names[10], names[11], names[12], names[13])
    (l.nextMember, l.previousMember, l.jobParent, l.firstJobChild) = (names[14], names[15], names[16], names[17])
    (l.nextJobChild, l.previousJobChild, l.nextWithId) = (names[18], names[19], names[20])
    l.isReaper = b.take(1) != 0
    l.countsOutside = b.take(1) != 0
    l.hasExited = b.take(1) != 0
    l.subtree = Int32(b.take(16))
    return l
}

/// One process: what the tree's lock guards, and what its own lock does.
private final class Member {
    let lock: CheckedWorld.Lock
    let links = (Word(), Word())
    let group, stage, status, usage: Word
    let pending, records, exiting, counted: Word
    /// By waiter: set by whoever wakes, under the tree's lock, and waited for without it.
    let news: [Check.Atomic<UInt64>]

    init(_ model: Model, _ world: CheckedWorld) {
        lock = world.makeLock("process", .object)
        (group, stage, status, usage) = (Word(), Word(), Word(), Word())
        (pending, records, exiting, counted) = (Word(), Word(), Word(), Word())
        news = (0..<waiters).map { model.atomic("news \($0)") }
    }
}

/// The tree. A process's number is its place, and so is a group's number: the number of the
/// process that would lead it.
private final class Tree {
    let model: Model
    let world: CheckedWorld
    let lock: CheckedWorld.Lock
    let plant: Plant
    let members: [Member]
    let groups: [Word]
    var groupNumbers = [Int32](repeating: 0, count: groupCount)
    var ids: ProcessIds<Int, Int>
    let session = Word()
    /// By group: what `countedInGroup` counts.
    let groupCounted: [Word]
    /// A parent that is to be told when the tree's lock is let go: `toldOutside`.
    var tellLater: (child: Int, parent: Int, info: SignalInfo)? = nil
    private(set) var isRunning = false
    /// The process whose memory is its parent's, and what wakes that parent.
    var borrower: Int? = nil
    let released: Check.Atomic<UInt64>

    init(_ model: Model, _ plant: Plant) {
        self.model = model
        self.plant = plant
        world = CheckedWorld(model)
        lock = world.makeLock("tree", .object)
        members = (0..<processCount).map { [world] _ in Member(model, world) }
        groups = (0..<groupCount).map { _ in Word() }
        groupCounted = (0..<groupCount).map { _ in Word() }
        ids = try! ProcessIds(limit: 300)
        released = model.atomic("released")
    }

    /// The setup is over: from here every word is one of the model's.
    func begin() {
        for (number, member) in members.enumerated() {
            let words = [("links", member.links.0), ("more links", member.links.1), ("group", member.group),
                         ("stage", member.stage), ("status", member.status), ("usage", member.usage),
                         ("pending", member.pending), ("records", member.records), ("exiting", member.exiting),
                         ("counted", member.counted)]
            for (name, word) in words { word.give(to: model, "\(number) \(name)") }
        }
        for (number, word) in groups.enumerated() { word.give(to: model, "group \(number)") }
        for (number, word) in groupCounted.enumerated() { word.give(to: model, "group \(number) counted") }
        session.give(to: model, "session")
        isRunning = true
    }

    var family: Family { Family(tree: self) }

    /// For the look at the end.
    func end() {
        isRunning = false
        for member in members {
            for word in [member.links.0, member.links.1, member.group, member.stage, member.status, member.usage,
                         member.pending, member.records, member.exiting, member.counted] {
                word.isOver = true
            }
        }
        for word in groups + groupCounted + [session] { word.isOver = true }
    }

    /// Holds the tree's lock.
    func locked<R>(_ body: (inout Family, inout Spinning) -> R) -> R {
        var context = Sleepable()
        var family = family
        return world.withLock(lock, &context) { spinning in body(&family, &spinning) }
    }

    /// Holds the lock of `member`, once the model has begun.
    func holding<R>(_ member: Int, _ body: () -> R) -> R {
        if !isRunning { return body() }
        var context = Sleepable()
        return world.withLock(members[member].lock, &context) { _ in body() }
    }
}

/// The signals of one process, which has one thread and blocks nothing.
private struct Threads: SignalTarget {
    let member: Member

    mutating func firstThread() -> Int? { nil }
    mutating func thread(after name: Int) -> Int? { nil }
    mutating func standing(of name: Int) -> ThreadStanding {
        ThreadStanding(serial: 1, number: 0, mask: .none, isParked: false, isEnding: false)
    }
    mutating func storeMask(_ mask: SignalSet, of name: Int) {}
    mutating func storeParked(_ isParked: Bool, of name: Int) {}
    mutating func ask(_ name: Int, _ bits: Attention, _: inout Spinning) {}
    /// Every signal has a handler, so none is thrown away at the post.
    mutating func action(of signal: Signal) -> SignalAction { SignalAction(handler: 0x1000) }
    mutating func pending(of name: Int?) -> SignalSet {
        var set = SignalSet(low: member.pending.load())
        if member.records.load() != 0 { set.insert(.child) }
        return set
    }
    mutating func throwAway(_ signals: SignalSet, of name: Int?) {
        member.pending.store(member.pending.load() & ~signals.low)
        if signals.contains(.child) { member.records.store(0) }
    }
    mutating func dequeue(_ signal: Signal, of name: Int?) -> SignalInfo? { nil }
    var isStopped: Bool { false }
    var isBorrowing: Bool { false }
    var realUser: UInt32 { 0 }
    mutating func stop(by signal: Signal) {}
    mutating func clearStop() {}
    mutating func takeUntoldStop() -> Signal? { nil }
    mutating func noteContinued() {}
    mutating func takeContinued() -> Bool { false }
}

private struct Family: SignalFamily, TreeFamily {
    let tree: Tree

    // MARK: TreeFamily

    mutating func withLinks<R>(_ member: Int, _ body: (inout Links) -> R) -> R {
        let words = tree.members[member].links
        let (first, second) = (words.0.load(), words.1.load())
        var links = unpack(first, second)
        let result = body(&links)
        let (newFirst, newSecond) = pack(links)
        if newFirst != first { words.0.store(newFirst) }
        if newSecond != second { words.1.store(newSecond) }
        return result
    }
    mutating func withGroup<R>(_ group: Int, _ body: (inout GroupLinks<Int, Int>) -> R) -> R {
        let was = tree.groups[group].load()
        var packed = Packer(word: was)
        var links = GroupLinks<Int, Int>()
        links.firstMember = packed.name()
        links.count = Int(packed.take(4))
        links.parentsOutside = Int(packed.take(4))
        links.isOrphaned = packed.take(1) != 0
        links.nextWithId = packed.name()
        let result = body(&links)
        var new = Packer()
        new.name(links.firstMember)
        new.put(UInt64(links.count), 4)
        new.put(UInt64(links.parentsOutside), 4)
        new.put(links.isOrphaned ? 1 : 0, 1)
        new.name(links.nextWithId)
        if new.word != was { tree.groups[group].store(new.word) }
        return result
    }
    mutating func withSession<R>(_ session: Int, _ body: (inout SessionLinks<Int>) -> R) -> R {
        let was = tree.session.load()
        var packed = Packer(word: was)
        var links = SessionLinks<Int>()
        links.leader = packed.name()
        links.groups = Int(packed.take(8))
        let result = body(&links)
        var new = Packer()
        new.name(links.leader)
        new.put(UInt64(links.groups), 8)
        if new.word != was { tree.session.store(new.word) }
        return result
    }
    mutating func withIds<R>(_ body: (inout ProcessIds<Int, Int>) -> R) -> R { body(&tree.ids) }
    mutating func number(of member: Int) -> Int32 { Int32(member) }
    mutating func number(ofGroup group: Int) -> Int32 { tree.groupNumbers[group] }
    mutating func number(ofSession session: Int) -> Int32 { 0 }
    mutating func session(of group: Int) -> Int { 0 }
    mutating func group(of member: Int) -> Int? {
        let value = tree.members[member].group.load()
        return value == 0 ? nil : Int(value) - 1
    }
    mutating func setGroup(_ group: Int?, of member: Int) {
        tree.members[member].group.store(group.map { UInt64($0) + 1 } ?? 0)
    }
    mutating func firstProcess() -> Int? { nil }
    mutating func process(after member: Int) -> Int? { nil }
    mutating func stage(of member: Int) -> ProcessStage {
        ProcessStage(rawValue: UInt64(tree.members[member].stage.load()))!
    }
    mutating func advance(_ member: Int, to stage: ProcessStage, _: inout Spinning) {
        tree.members[member].stage.store(UInt64(stage.rawValue))
    }
    mutating func setEnded(_ member: Int, _ ended: Ended) { tree.members[member].status.store(1) }
    mutating func ended(of member: Int) -> Ended? {
        tree.members[member].status.load() == 0
            ? nil : Ended(status: .exited(0), own: ResourceUsage(), children: ResourceUsage())
    }
    mutating func childrensUsage(of member: Int) -> ResourceUsage { ResourceUsage() }
    /// Counts the children that were collected.
    mutating func addChildrensUsage(_ usage: ResourceUsage, to member: Int) {
        tree.members[member].usage.store(tree.members[member].usage.load() + 1)
    }
    mutating func forget(_ member: Int) {}
    mutating func ignoresChildren(_ member: Int, _: inout Spinning) -> Bool { false }
    mutating func endBorrowing(_ member: Int, _: inout Spinning) {
        if tree.borrower == member { tree.released.store(1, ordering: .releasing) }
    }
    mutating func isStoppedBySignal(_ member: Int, _: inout Spinning) -> Bool { false }
    mutating func takeStopReport(_ member: Int, consume: Bool, _: inout Spinning) -> Signal? { nil }
    mutating func takeContinuedReport(_ member: Int, consume: Bool, _: inout Spinning) -> Bool { false }
    mutating func users(of member: Int, _: inout Spinning) -> (user: UInt32, group: UInt32, real: UInt32) { (0, 0, 0) }
    mutating func groupSignals(of member: Int, _: inout Spinning) -> UInt64 {
        if tree.plant == .countedInGroup && tree.isRunning && tree.model.mutated("the group counts") {
            return tree.groupCounted[group(of: member)!].load()
        }
        return tree.holding(member) { tree.members[member].counted.load() }
    }
    mutating func countGroupSignal(_ member: Int, _: inout Spinning) {
        if tree.plant == .countedInGroup && tree.model.mutated("the group counts") {
            let word = tree.groupCounted[group(of: member)!]
            word.store(word.load() + 1)
            return
        }
        tree.holding(member) { tree.members[member].counted.store(tree.members[member].counted.load() + 1) }
    }
    mutating func refusal(of signal: Signal?, by caller: Int, to target: Int, _: inout Spinning) -> Errno? { nil }
    mutating func hidden(_ target: Int, from caller: Int, _: inout Spinning) -> Errno? { nil }
    mutating func hasExecuted(_ member: Int, _: inout Spinning) -> Bool { false }
    mutating func send(_ info: SignalInfo, to member: Int, _ spinning: inout Spinning) {
        deliverPost(info.signal, to: member, thread: nil, current: 0, &spinning) { target, _ in
            target.member.pending.store(target.member.pending.load() | SignalSet(info.signal).low)
        }
    }
    mutating func announceZombie(_ child: Int, _ spinning: inout Spinning) {
        if tree.plant == .notAnnounced && tree.model.mutated("the new parent is not told") { return }
        tellOfZombie(child, &spinning)
    }
    mutating func tellOfExit(_ child: Int, _ code: SignalInfo.Code, status: Int32, _ spinning: inout Spinning) {
        guard let parent = parent(of: child) else { return }
        if tree.plant == .toldOutside && tree.model.mutated("told outside the lock") {
            tree.tellLater = (child, parent, SignalInfo(.child, code))
            return
        }
        tellParent(child, SignalInfo(.child, code), &spinning)
        wakeWaiters(of: parent, &spinning)
    }

    // MARK: SignalFamily

    mutating func parent(of member: Int) -> Int? { withLinks(member) { $0.parent } }
    mutating func outside(_ member: Int) -> SignalCondition {
        tree.members[member].exiting.load() != 0 ? .exiting : .none
    }
    mutating func withSignals<R>(
        of member: Int, _ spinning: inout Spinning, _ body: (inout Family, inout Threads, inout Spinning) -> R
    ) -> R {
        var target = Threads(member: tree.members[member])
        if !tree.isRunning { return body(&self, &target, &spinning) }
        var context = Sleepable()
        return tree.world.withLock(tree.members[member].lock, &context) { inner in body(&self, &target, &inner) }
    }
    mutating func wakeWaiters(of member: Int, _: inout Spinning) {
        if !tree.isRunning { return }
        for news in tree.members[member].news { news.store(1, ordering: .releasing) }
    }
    mutating func wakeStopped(of member: Int, _ target: inout Threads, _: inout Spinning) {}
    mutating func isRecordQueued(_ child: Int, _ parent: inout Threads) -> Bool {
        parent.member.records.load() & 1 << child != 0
    }
    mutating func writeRecord(_ child: Int, _ parent: inout Threads, _: SignalInfo) {}
    mutating func queueRecord(_ child: Int, _ parent: inout Threads) {
        parent.member.records.store(parent.member.records.load() | 1 << child)
    }
    mutating func unqueueRecord(_ child: Int, _ parent: inout Threads) {
        parent.member.records.store(parent.member.records.load() & ~(1 << child))
    }
    mutating func handRecord(_ child: Int, _ parent: inout Threads, to next: Int) {}
}

/// A fork in the setup: its number is taken, as fork reserves it, and it is entered.
private func born(_ family: inout Family, _ child: Int, of parent: Int, _ spinning: inout Spinning) {
    family.tree.ids.mark(.process, Int32(child))
    family.enterChild(child, of: parent, noWait: false, &spinning)
}

/// Process 0, `init`, and then each of `parents` with the next number, forked by the
/// kernel's own steps. All in session 0 and group 0.
private func made(_ model: Model, _ plant: Plant, parents: [Int]) -> Tree {
    let tree = Tree(model, plant)
    var family = tree.family
    // Sound: the setup is one thread, and takes no lock.
    var spinning = unsafe Spinning()
    family.enterFirst(0, 0, &spinning)
    for (at, parent) in ([0] + parents).enumerated() {
        born(&family, at + 1, of: parent, &spinning)
        if at == 0 { try! family.acquireReaper(1) }
    }
    return tree
}

/// The parent of every record is its child's, and it takes records still.
private func wrongRecord(_ tree: Tree) -> String? {
    tree.end()
    var family = tree.family
    for number in 0..<processCount {
        let records = tree.members[number].records.load()
        for child in 0..<processCount where records & 1 << child != 0 {
            if family.stage(of: child) == .gone { return "the record of a collected child is queued" }
            if family.parent(of: child) != number { return "a record is on the queue of another than the parent" }
            if tree.members[number].exiting.load() != 0 { return "a record is on an exiting process's queue" }
        }
    }
    return nil
}

/// A process whose one thread takes it apart, in the kernel's order.
private struct Exiting: ExitHost {
    let tree: Tree
    let number: Int
    /// 1 while it has its memory. Nil for one that the model does not look at.
    var memory: Check.Atomic<UInt64>? = nil

    func stopTakingSignals(_ context: inout Sleepable) {
        tree.locked { family, spinning in
            family.withSignals(of: number, &spinning) { _, target, _ in
                target.member.exiting.store(1)
                target.throwAway(.all, of: nil)
            }
            family.advance(number, to: .exiting, &spinning)
        }
    }
    func closeFiles(_ context: inout Sleepable) {}
    func giveBackMemory(_ context: inout Sleepable) {
        memory?.store(0, ordering: .relaxed)
        if tree.plant == .wokenEarly && tree.model.mutated("woken before the zombie is there") {
            tree.released.store(1, ordering: .releasing)
        }
    }
    func letGoOfTheRest(_ context: inout Sleepable) {}
    func leaveTerminal(_ context: inout Sleepable) {}
    func becomeZombie(_ status: Processes.ExitStatus, _ context: inout Sleepable) {
        tree.locked { family, spinning in
            family.leaveAsZombie(number, status: status, usage: ResourceUsage(), &spinning)
        }
    }

    func exitInOrder(_ status: Processes.ExitStatus, _ context: inout Sleepable) {
        if tree.plant != .memoryLast || !tree.model.mutated("woken before the memory is given back") {
            return takeApart(status, &context)
        }
        stopTakingSignals(&context)
        closeFiles(&context)
        letGoOfTheRest(&context)
        leaveTerminal(&context)
        becomeZombie(status, &context)
        giveBackMemory(&context)
    }
}

/// Exit, from step 2 on.
private func exit(_ tree: Tree, _ number: Int, memory: Check.Atomic<UInt64>? = nil) {
    var context = Sleepable()
    Exiting(tree: tree, number: number, memory: memory).exitInOrder(.exited(0), &context)
    if let later = tree.tellLater {
        tree.tellLater = nil
        var family = tree.family
        // Sound: a planted step, which holds no lock where it should.
        var spinning = unsafe Spinning()
        family.withSignals(of: later.parent, &spinning) { _, target, spinning in
            _ = target.post(.child, to: nil, current: 0, .none, &spinning) { target, _ in
                target.member.records.store(target.member.records.load() | 1 << later.child)
            }
        }
    }
}

/// 2's child 3 has 2's memory, and exits. 2 goes on when it is woken: the memory is its own
/// again by then, and the child a zombie, which `posix_spawn` looks for once.
private func borrowerExits(_ plant: Plant) -> (Model) -> Void {
    { model in
        let tree = made(model, plant, parents: [1, 2])
        tree.borrower = 3
        tree.begin()
        let memory = model.atomic("memory", UInt64(1))
        _ = model.thread("child") { exit(tree, 3, memory: memory) }
        _ = model.thread("vfork's parent") {
            _ = tree.released.wait(ordering: .acquiring) { $0 != 0 }
            model.expect(memory.load(ordering: .relaxed) == 0, "woken while the child has the memory")
            let stage = tree.locked { family, _ in family.stage(of: 3) }
            model.expect(stage == .zombie, "woken and the child is no zombie")
        }
        model.atEnd { wrongRecord(tree) }
    }
}

/// Fork's step 2 for process `number`, whose look acts on what it finds.
private struct Forking: ForkHost {
    let tree: Tree
    let number: Int

    func noteSignals(_ context: inout Sleepable) -> UInt64 {
        tree.locked { family, spinning in family.signalsNoted(by: number, &spinning) }
    }
    func hasSignalToActOn(_ context: inout Sleepable) -> Bool {
        tree.holding(number) {
            if tree.members[number].pending.load() == 0 { return false }
            tree.members[number].pending.store(0)
            return true
        }
    }
    func noteThenLook(_ context: inout Sleepable) -> UInt64? {
        if tree.plant != .looksFirst || !tree.model.mutated("looks before it notes") { return noteFirst(&context) }
        if hasSignalToActOn(&context) { return nil }
        return noteSignals(&context)
    }
}

private enum Waited { case collected, noChild }

/// `wait4` for `selection` by a thread of `waiter`, as waiter `me`: the kernel's look, and
/// with nothing there a sleep.
private func wait(_ tree: Tree, _ waiter: Int, _ me: Int, _ selection: WaitSelection) -> Waited {
    let news = tree.members[waiter].news[me]
    var report = ChildReport()
    while true {
        let takesLater = tree.plant == .takenLater && tree.model.mutated("taken after the lock is let go")
        let look = tree.locked { family, spinning in
            // Cleared under the lock, as a waiter joins its list under it.
            news.store(0, ordering: .relaxed)
            let options: WaitOptions = takesLater ? .exited | .noWait : .exited
            return family.look(waiter, selection, options, &report, &spinning)
        }
        switch look {
        case .found:
            if takesLater {
                tree.locked { family, spinning in
                    let child = Int(report.process)
                    let isThere = family.stage(of: child) == .zombie
                    tree.model.expect(isThere, "one zombie is collected twice")
                    if isThere { family.collect(child, &spinning) }
                }
            }
            return .collected
        case .noChild:
            return .noChild
        case .nothing:
            _ = news.wait(ordering: .acquiring) { $0 != 0 }
        }
    }
}

/// `init`, 2 which only is a parent, 3 and its child 4. Both of those exit, and `init` waits
/// for 4, which it reaps.
private func parentAndChild(_ plant: Plant) -> (Model) -> Void {
    { model in
        let tree = made(model, plant, parents: [1, 2, 3])
        tree.begin()
        _ = model.thread("parent") { exit(tree, 3) }
        _ = model.thread("child") { exit(tree, 4) }
        _ = model.thread("reaper") {
            let selection = WaitSelection(kind: WaitSelection.processKind, id: 4)
            // It is no child of `init` until its parent has exited.
            var waited = Waited.noChild
            while waited == .noChild {
                waited = wait(tree, 1, 0, selection)
                if waited == .noChild {
                    _ = tree.members[1].news[0].wait(ordering: .acquiring) { $0 != 0 }
                    tree.members[1].news[0].store(0, ordering: .relaxed)
                }
            }
        }
        model.atEnd { wrongRecord(tree) }
    }
}

/// Two threads of 2 wait for its only child, which exits.
private func twoWaiters(_ plant: Plant) -> (Model) -> Void {
    { model in
        let tree = made(model, plant, parents: [1, 2])
        tree.begin()
        _ = model.thread("child") { exit(tree, 3) }
        let collected = model.atomic("collected", UInt64(0))
        for me in 0..<waiters {
            _ = model.thread("waiter \(me)") {
                let any = WaitSelection(kind: WaitSelection.allKind, id: 0)
                if wait(tree, 2, me, any) == .collected {
                    _ = collected.wrappingAdd(1, ordering: .relaxed)
                    // The other may sleep for a child that is no more.
                    tree.locked { family, spinning in family.wakeWaiters(of: 2, &spinning) }
                }
            }
        }
        model.atEnd {
            if let wrong = wrongRecord(tree) { return wrong }
            return tree.members[2].usage.load() == 1 ? nil : "the child's usage is not added once"
        }
    }
}

/// 2 is a shell with its own group, 3 its child with its own, which forks 4 while the shell
/// signals that group, and may move 3 into its own.
private func groupAndFork(_ plant: Plant, moves: Bool) -> (Model) -> Void {
    { model in
        let tree = made(model, plant, parents: [1])
        var family = tree.family
        // Sound: the setup is one thread, and takes no lock.
        var spinning = unsafe Spinning()
        tree.groupNumbers[2] = 2
        try! family.setGroup(of: 2, to: 2, by: 2, new: 2, &spinning)
        born(&family, 3, of: 2, &spinning)
        tree.ids.mark(.process, 4)
        tree.groupNumbers[3] = 3
        try! family.setGroup(of: 3, to: 3, by: 3, new: 3, &spinning)
        tree.begin()
        _ = model.thread("forks") {
            var context = Sleepable()
            var isCommitted = false
            while !isCommitted {
                // Step 2. With a signal to act on, fork restarts.
                guard let noted = Forking(tree: tree, number: 3).noteThenLook(&context) else { continue }
                isCommitted = tree.locked { family, spinning in
                    if !family.commitChild(4, of: 3, noted: noted, noWait: false, &spinning) { return false }
                    // Every send to the group is over or has not begun: one that is pending
                    // here has passed the child by.
                    let pending = tree.holding(3) { tree.members[3].pending.load() }
                    model.expect(pending == 0, "the child is made and has missed a signal to its group")
                    return true
                }
            }
        }
        _ = model.thread("signals") {
            tree.locked { family, spinning in
                do throws(Errno) {
                    try family.kill(-3, number: user.rawValue, by: 2, &spinning)
                } catch {
                    model.expect(error == .ESRCH, "kill fails")
                    return
                }
                // A child that is in the group gets it too.
                if family.stage(of: 4) == .alive && family.group(of: 4) == 3 {
                    let pending = tree.holding(4) { tree.members[4].pending.load() }
                    model.expect(pending != 0, "a member of the group is passed over")
                }
            }
        }
        if moves {
            _ = model.thread("moves") {
                tree.locked { family, spinning in
                    do throws(Errno) {
                        try family.setGroup(of: 3, to: 2, by: 2, new: 5, &spinning)
                    } catch {
                        model.expect(false, "the shell cannot move its child")
                    }
                }
            }
        }
    }
}

struct ProcessModels {
    @Test func aParentAndAChildThatExit() {
        verify("a parent and a child that exit, a reaper that waits", nil, parentAndChild(.nothing))
    }

    @Test func twoWaitersOneZombie() {
        verify("two waiters, one zombie", nil, twoWaiters(.nothing))
    }

    @Test func aSignalToAGroup() {
        verify("a signal to a group against a fork", nil, groupAndFork(.nothing, moves: false))
        verify("a signal to a group against a fork and a move", nil, groupAndFork(.nothing, moves: true))
    }

    @Test func whatWakesVforksParent() {
        verify("a borrowing child exits", nil, borrowerExits(.nothing))
    }

    @Test func plantedBugsAreFound() {
        verify("a parent and a child that exit", .assertion, plant: "told outside the lock", shorten: 0,
               parentAndChild(.toldOutside))
        verify("a parent and a child that exit", .deadlock, plant: "the new parent is not told", shorten: 0,
               parentAndChild(.notAnnounced))
        verify("two waiters, one zombie", .assertion, plant: "taken after the lock is let go", shorten: 0,
               twoWaiters(.takenLater))
        verify("a signal to a group against a fork", .assertion, plant: "looks before it notes", shorten: 0,
               groupAndFork(.looksFirst, moves: false))
        verify("a signal to a group against a fork and a move", .assertion, plant: "the group counts", shorten: 0,
               groupAndFork(.countedInGroup, moves: true))
        verify("a borrowing child exits", .assertion, plant: "woken before the memory is given back", shorten: 0,
               borrowerExits(.memoryLast))
        verify("a borrowing child exits", .assertion, plant: "woken before the zombie is there", shorten: 0,
               borrowerExits(.wokenEarly))
    }
}
