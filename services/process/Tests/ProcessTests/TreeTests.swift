// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals
import Testing
@testable import Processes

private struct Random {
    var state: UInt64
    mutating func below(_ limit: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(limit))
    }
    mutating func one<T>(of list: [T]) -> T? { list.isEmpty ? nil : list[below(list.count)] }
}

/// Small, so that numbers wrap around and meet the marks of groups, sessions and subtrees.
private let limit: Int32 = 300

/// The steps and the model, side by side.
private struct Run: ~Copyable {
    var world = World(limit: limit)
    var model = Model()
    var random: Random
    var last: Int32 = 0
    /// How often each zombie was collected.
    var collections: [Int: Int] = [:]
    var statuses: Int32 = 0

    init(seed: UInt64) {
        random = Random(state: seed)
        var spinning = World.context()
        // Process 0, which leads session 0 and group 0.
        let zero = world.newProcess(0)
        let group = world.newGroup(0, world.newSession(0))
        world.all = [zero]
        world.enterFirst(zero, group, &spinning)
        model.processes = [MProc(number: 0, parent: 0, real: 0, reaper: 0, group: 0, subtree: 0, user: 0)]
        model.processes[0].isReaper = true
        model.groups = [MGroup(number: 0, session: 0)]
        model.sessions = [(0, 0)]
        // Process 1, its child, and a reaper.
        fork(0, noWait: false, &spinning)
        try! world.acquireReaper(1)
        model.processes[1].isReaper = true
    }

    mutating func fork(_ parent: Int, noWait: Bool, _ spinning: inout Spinning) {
        guard let expected = model.nextNumber(after: last, limit: limit) else {
            #expect(throws: Errno.EAGAIN) { try world.ids.reserve() }
            return
        }
        let number = try! world.ids.reserve()
        #expect(number == expected)
        last = number
        let child = world.newProcess(number)
        world.processes[child].user = world.processes[parent].user
        // The record is made under the forker's lock.
        let noted = world.signalsNoted(by: parent, &spinning)
        world.all.insert(child, at: 0)
        #expect(world.commitChild(child, of: parent, noted: noted, noWait: noWait, &spinning))
        #expect(model.fork(parent, number: number, noWait: noWait) == child)
    }

    /// Alive, and not process 0.
    var running: [Int] { model.live.filter { $0 != 0 && !model.processes[$0].isZombie } }

    mutating func exit(_ p: Int, _ spinning: inout Spinning) {
        statuses += 1
        let usage = UInt64(random.below(100))
        var own = ResourceUsage()
        own.userTime = usage
        world.advance(p, to: .exiting, &spinning)
        world.processes[p].stopped = nil
        model.processes[p].isStopped = false
        // Its queue is emptied, with the records about its children.
        for child in world.processes.indices where world.processes[child].recordOn == p {
            world.processes[child].recordOn = nil
        }
        world.leaveAsZombie(p, status: .exited(statuses), usage: own, &spinning)
        model.exit(p, status: statuses, usage: usage)
    }

    private mutating func wanted(_ waiter: Int) -> WaitSelection {
        let child = random.one(of: model.children(waiter) + model.orphans(waiter)) ?? random.below(model.processes.count)
        let p = model.processes[child]
        let group = model.groups[p.group]
        return switch random.below(10) {
        case 0: WaitSelection(kind: WaitSelection.processKind, id: Int64(p.number))
        case 1: WaitSelection(kind: WaitSelection.groupKind, id: Int64(group.number))
        case 2: WaitSelection(kind: WaitSelection.sessionKind, id: Int64(model.sessions[group.session].number))
        case 3: WaitSelection(kind: WaitSelection.userKind, id: Int64(p.user))
        case 4: WaitSelection(kind: WaitSelection.groupIdKind, id: Int64(p.user + 100))
        case 5: WaitSelection(kind: WaitSelection.processKind, id: 0)
        case 6: WaitSelection(kind: 1, id: 0)
        default: WaitSelection(kind: WaitSelection.allKind, id: 0)
        }
    }

    private func fits(_ child: Int, _ selection: WaitSelection, _ options: WaitOptions) -> Bool {
        let p = model.processes[child], group = model.groups[p.group]
        let number = Int32(selection.id)
        let chosen = switch selection.kind {
        case 7: true
        case 0: p.number == number
        case 2: group.number == number
        case 3: model.sessions[group.session].number == number
        case 5: p.user == UInt32(number)
        case 6: p.user + 100 == UInt32(number)
        default: false
        }
        return chosen && (options.contains(.exited) || !p.isZombie)
    }

    private func hasNews(_ child: Int, _ options: WaitOptions) -> Bool {
        let p = model.processes[child]
        if p.isZombie { return true }
        if p.isStopped && !p.isStopWaited {
            if options.contains(.stopped) || (options.contains(.trapped) && p.debugger != nil) { return true }
        }
        return options.contains(.continued) && p.isContinued
    }

    mutating func wait(_ waiter: Int, _ spinning: inout Spinning) {
        var options = WaitOptions.exited
        if random.below(4) == 0 { options = options | .stopped }
        if random.below(4) == 0 { options = options | .continued }
        if random.below(4) == 0 { options = options | .trapped }
        if random.below(8) == 0 { options = options | .noWait }
        if random.below(10) == 0 { options = .stopped | .continued }
        var selection = wanted(waiter)
        selection = world.resolve(selection, for: waiter)
        var expected = selection
        if Int32(truncatingIfNeeded: expected.id) == 0 && (expected.kind == 0 || expected.kind == 2) {
            expected = WaitSelection(kind: 2, id: Int64(model.groups[model.processes[waiter].group].number))
        }
        #expect(selection.kind == expected.kind && selection.id == expected.id)
        let fitting = model.children(waiter).filter { fits($0, selection, options) }
        let news = fitting.filter { hasNews($0, options) }
        var report = ChildReport()
        let look = world.look(waiter, selection, options, &report, &spinning)
        if news.isEmpty {
            let isAny = !fitting.isEmpty || model.orphans(waiter).contains { fits($0, selection, options) }
            #expect(look == (isAny ? .nothing : .noChild))
            return
        }
        #expect(look == .found)
        guard look == .found, let child = news.first(where: { model.processes[$0].number == report.process }) else {
            Issue.record("wait found \(report.process), and the model has \(news.map { model.processes[$0].number })")
            return
        }
        let p = model.processes[child]
        #expect(report.user == p.user)
        if p.isZombie {
            #expect(report.code == .exited && report.value == p.status && report.status == (p.status & 0xff) << 8)
            #expect(report.own.userTime == p.usage + p.childrensUsage)
            #expect(report.children.userTime == p.childrensUsage)
            if !options.contains(.noWait) {
                if p.parent == p.real { collections[child, default: 0] += 1 }
                model.collect(child)
            }
        } else if report.code == .continued {
            #expect(options.contains(.continued) && p.isContinued)
            if !options.contains(.noWait) { model.processes[child].isContinued = false }
        } else {
            #expect(report.code == .stopped || report.code == .trapped)
            #expect((report.code == .trapped) == (options.contains(.trapped) && p.debugger != nil))
            #expect(report.status == report.value << 8 | 0o177)
            if !options.contains(.noWait) { model.processes[child].isStopWaited = true }
        }
    }

    mutating func startSession(_ p: Int, _ spinning: inout Spinning) {
        let number = model.processes[p].number
        let session = world.newSession(number)
        let group = world.newGroup(number, session)
        let isRefused = model.groups[model.processes[p].group].number == number || model.liveGroup(numbered: number) != nil
        var error: Errno? = nil
        do throws(Errno) { try world.startSession(p, group, session, &spinning) } catch let failed { error = failed }
        #expect(error == (isRefused ? .EPERM : nil))
        // Both are added, in step, whether they are used or not.
        model.sessions.append((number, isRefused ? nil : p))
        model.groups.append(MGroup(number: number, session: model.sessions.count - 1))
        if !isRefused { model.move(p, to: group) }
    }

    mutating func setGroup(_ caller: Int, _ spinning: inout Spinning) {
        let target = switch random.below(6) {
        case 0, 1: caller
        case 2: random.one(of: running + model.live) ?? caller
        default: random.one(of: model.children(caller)) ?? caller
        }
        let number = model.processes[target].number
        let inSession = model.live.filter { model.session($0) == model.session(caller) }
        let wanted: Int32 = switch random.below(5) {
        case 0, 1: number
        case 2: model.groups[model.processes[random.one(of: inSession)!].group].number
        case 3: model.groups[model.processes[random.one(of: model.live)!].group].number
        default: Int32(random.below(Int(limit)))
        }
        if wanted == 0 { return }
        let ownSession = model.session(caller)
        let new = world.newGroup(number, ownSession)
        model.groups.append(MGroup(number: number, session: ownSession))

        var expected: Errno? = nil
        if target != caller {
            var at = target
            while at != caller && at != 0 { at = model.processes[at].real }
            if model.processes[target].isZombie || at != caller {
                expected = .ESRCH
            } else if model.session(target) != ownSession {
                expected = .EPERM
            } else if model.processes[target].hasExecuted {
                expected = .EACCES
            }
        }
        var found: Int? = nil
        if expected == nil {
            found = model.liveGroup(numbered: wanted)
            if model.sessions[model.session(target)].leader == target {
                expected = .EPERM
            } else if let found {
                if found != model.processes[target].group && model.groups[found].session != ownSession { expected = .EPERM }
            } else if wanted != number {
                expected = .EPERM
            }
        }
        var error: Errno? = nil
        do throws(Errno) {
            var moved = caller
            if target != caller { moved = try world.childToMove(number, by: caller, &spinning) }
            try world.setGroup(of: moved, to: wanted, by: caller, new: new, &spinning)
        } catch let failed {
            error = failed
        }
        #expect(error == expected)
        if expected == nil {
            if let found {
                if found != model.processes[target].group { model.move(target, to: found) }
            } else {
                model.move(target, to: new)
            }
        }
    }

    mutating func kill(_ caller: Int, _ spinning: inout Spinning) {
        let number: Int32 = random.below(3) == 0 ? 0 : 15
        let some = model.processes[random.one(of: model.live)!]
        let pid: Int32 = switch random.below(6) {
        case 0: some.number
        case 1: -model.groups[some.group].number
        case 2: 0
        case 3: -1
        case 4: -Int32(random.below(Int(limit)))
        default: Int32(random.below(Int(limit)))
        }
        let mine = model.processes[caller].user
        func refused(_ to: Int) -> Bool { mine != 0 && model.processes[to].user != mine }
        var expected: Errno? = nil
        var targets: [Int] = []
        var isGroup = false
        if pid > 0 {
            if let target = model.process(numbered: pid) {
                if refused(target) { expected = .EPERM } else { targets = [target] }
            } else {
                expected = .ESRCH
            }
        } else {
            isGroup = true
            var all: [Int] = []
            if pid == -1 {
                all = model.live.filter { $0 != caller && !model.processes[$0].isZombie }
            } else if let group = pid == 0 ? model.processes[caller].group : model.liveGroup(numbered: -pid) {
                all = model.members(group)
            }
            all = all.filter { model.processes[$0].number > 1 }
            targets = all.filter { !refused($0) }
            if targets.isEmpty { expected = all.isEmpty ? .ESRCH : .EPERM }
        }
        var error: Errno? = nil
        do throws(Errno) { try world.kill(pid, number: number, by: caller, &spinning) } catch let failed { error = failed }
        #expect(error == expected, "kill \(pid) by \(model.processes[caller].number)")
        if number == 0 { return }
        let counts = targets.map { world.processes[$0].groupSignals }
        for target in targets { model.signal(number, target) }
        if isGroup { #expect(counts.allSatisfy { $0 > 0 }) }
    }

    mutating func step() {
        var spinning = World.context()
        guard let p = random.one(of: running) else { return }
        switch random.below(20) {
        case 0, 1, 2, 3:
            if model.live.count < 40 { fork(p, noWait: random.below(8) == 0, &spinning) }
        case 4, 5, 6:
            if p > 1 { exit(p, &spinning) }
        case 7, 8, 9: wait(p, &spinning)
        case 10: startSession(p, &spinning)
        case 11, 12: setGroup(p, &spinning)
        case 13:
            if random.below(2) == 0 {
                let was = model.processes[p].isReaper
                var error: Errno? = nil
                do throws(Errno) { try world.acquireReaper(p) } catch let failed { error = failed }
                #expect(error == (was ? .EBUSY : nil))
                model.processes[p].isReaper = true
            } else {
                let is_ = p != 1 && model.processes[p].isReaper
                var error: Errno? = nil
                do throws(Errno) { try world.releaseReaper(p, &spinning) } catch let failed { error = failed }
                #expect(error == (is_ ? nil : .EINVAL))
                if is_ { model.abandon(p, isCollected: false) }
            }
        case 14:
            // A debugger takes a process, or lets one go.
            guard let child = random.one(of: running.filter { $0 > 1 && $0 != p }) else { return }
            if model.processes[child].debugger == nil {
                world.attach(p, to: child, &spinning)
                model.processes[child].debugger = p
                model.reparent(child, to: p, asReal: false)
            } else {
                world.detach(child, &spinning)
                model.processes[child].debugger = nil
                model.reparent(child, to: model.processes[child].real, asReal: false)
            }
        case 15, 16:
            guard let other = random.one(of: running) else { return }
            if other <= 1 { return }
            let change = random.below(8)
            if change < 5 {
                world.processes[other].stopped = .stop
                world.processes[other].isStopWaited = false
                model.processes[other].isStopped = true
                model.processes[other].isStopWaited = false
            } else if change < 7 {
                world.processes[other].stopped = nil
                world.processes[other].isContinued = true
                model.processes[other].isStopped = false
                model.processes[other].isContinued = true
            } else {
                world.processes[other].hasExecuted = true
                model.processes[other].hasExecuted = true
            }
        case 17:
            let ignores = random.below(3) == 0
            world.processes[p].ignoresChildren = ignores
            model.processes[p].ignoresChildren = ignores
        case 18:
            let user = UInt32(random.below(3))
            world.processes[p].user = user
            model.processes[p].user = user
        default: kill(p, &spinning)
        }
    }

    // MARK: After each step

    /// The places in a list, which must be linked both ways.
    private mutating func list(
        _ first: Int?, _ next: (TreeLinks<Int, Int>) -> Int?, _ previous: (TreeLinks<Int, Int>) -> Int?
    ) -> [Int] {
        var found: [Int] = []
        var at = first, before: Int? = nil
        while let member = at, found.count <= world.processes.count {
            found.append(member)
            #expect(previous(world.processes[member].links) == before)
            before = member
            at = next(world.processes[member].links)
        }
        return found.sorted()
    }

    mutating func check() {
        #expect(world.sent.sorted() == model.sent.sorted())
        #expect(world.told.sorted() == model.told.sorted())
        (world.sent, model.sent, world.told, model.told) = ([], [], [], [])
        #expect(world.all.sorted() == model.live)
        for (member, expected) in model.processes.enumerated() {
            let real = world.processes[member]
            #expect((real.stage == .gone) == expected.isGone)
            if expected.isGone { continue }
            let links = real.links
            #expect((real.stage == .zombie) == expected.isZombie)
            #expect(member == 0 || links.parent == expected.parent, "parent of \(expected.number)")
            #expect(member == 0 || links.realParent == expected.real, "real parent of \(expected.number)")
            #expect(links.reaper == expected.reaper, "reaper of \(expected.number)")
            #expect(links.debugger == expected.debugger)
            #expect(links.orphanOf == expected.orphanOf, "orphan \(expected.number)")
            #expect(links.isReaper == expected.isReaper)
            #expect(links.subtree == expected.subtree)
            #expect(real.group == expected.group)
            #expect(real.childrensUsage.userTime == expected.childrensUsage)
            #expect((real.stopped != nil) == expected.isStopped)
            // The record is on the queue of the current parent, or on none.
            #expect(real.recordOn == nil || real.recordOn == links.parent)
            let children = list(links.firstChild, { $0.nextSibling }, { $0.previousSibling })
            #expect(children == model.children(member))
            #expect(list(links.firstOrphan, { $0.nextOrphan }, { $0.previousOrphan }) == model.orphans(member))
            let reapees = list(links.firstReapee, { $0.nextReapee }, { $0.previousReapee })
            #expect(reapees == model.live.filter { $0 != 0 && model.processes[$0].reaper == member })
            let jobs = list(links.firstJobChild, { $0.nextJobChild }, { $0.previousJobChild })
            #expect(jobs == model.live.filter {
                $0 != 0 && !model.processes[$0].isZombie && model.jobParent($0) == member
            })
        }
        for (number, group) in model.groups.enumerated() {
            let members = model.members(number)
            let real = world.groups[number].links
            #expect(real.count == members.count)
            if members.isEmpty { continue }
            #expect(list(real.firstMember, { $0.nextMember }, { $0.previousMember }) == members)
            #expect(real.parentsOutside == model.count(number), "parents outside of \(group.number)")
            #expect(real.isOrphaned == group.isOrphaned, "orphaned \(group.number)")
            #expect(world.group(numbered: group.number) == number)
            #expect(world.sessions[group.session].links.leader == model.sessions[group.session].leader)
        }
        for member in model.live { #expect(world.process(numbered: model.processes[member].number) == member) }
        for (child, times) in collections { #expect(times == 1, "\(child) is collected \(times) times") }
    }

    mutating func checkIds() {
        for number in 2..<limit {
            #expect(world.ids.isTaken(number) == model.isTaken(number), "the number \(number)")
        }
    }
}

@Suite struct TreeAgainstModel {
    @Test(arguments: 0..<16) func randomForksExitsWaits(seed: Int) {
        var run = Run(seed: UInt64(seed) &* 0x9e37_79b9_7f4a_7c15)
        for step in 0..<1000 {
            run.step()
            run.check()
            if step % 50 == 0 { run.checkIds() }
        }
        run.checkIds()
        // It did reach far.
        #expect(run.collections.count > 20)
    }

    /// A stand-in that is found by way of a zombie reaper, and the reaper above it gives up.
    /// Random steps seldom come here.
    @Test func aStandInChangesWithAReaperInBetween() {
        var run = Run(seed: 1)
        var spinning = World.context()
        // Numbers 1 is init. 2 is its child and a reaper, 3 that one's child and a reaper too.
        run.fork(1, noWait: false, &spinning)
        try! run.world.acquireReaper(2)
        run.model.processes[2].isReaper = true
        run.fork(2, noWait: false, &spinning)
        try! run.world.acquireReaper(3)
        run.model.processes[3].isReaper = true
        run.fork(3, noWait: false, &spinning)
        // 2 leaves the group, so it holds it from outside for its own children.
        let number = run.model.processes[2].number
        let group = run.world.newGroup(number, 0)
        run.model.groups.append(MGroup(number: number, session: 0))
        try! run.world.setGroup(of: 2, to: number, by: 2, new: group, &spinning)
        run.model.move(2, to: run.model.groups.count - 1)
        run.check()
        run.exit(3, &spinning)
        run.check()
        let held = run.model.count(run.model.processes[4].group)
        try! run.world.releaseReaper(2, &spinning)
        run.model.abandon(2, isCollected: false)
        run.check()
        #expect(run.model.count(run.model.processes[4].group) == held - 1)
    }
}
