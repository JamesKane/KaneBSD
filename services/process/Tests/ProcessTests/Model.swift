// SPDX-License-Identifier: BSD-2-Clause
//
// A second account of the tree, taken from stock's `kern_fork.c`, `kern_exit.c` and
// `kern_proc.c`, and not from the steps under test. It keeps no lists and no counts: whatever
// can be worked out from the processes is worked out again each time it is asked for.

struct MProc {
    var number: Int32
    /// `p_pptr`, and `p_oppid` as the process that it names.
    var parent: Int
    var real: Int
    var reaper: Int
    var debugger: Int? = nil
    /// Whose `p_orphans` it is on.
    var orphanOf: Int? = nil
    var group: Int
    var isReaper = false
    var subtree: Int32
    var isExiting = false
    var isZombie = false
    var isGone = false
    var user: UInt32
    var isStopped = false
    var isStopWaited = false
    var isContinued = false
    var ignoresChildren = false
    var hasExecuted = false
    var status: Int32 = 0
    /// Its own usage and that of its collected children, in one number.
    var usage: UInt64 = 0
    var childrensUsage: UInt64 = 0
}

struct MGroup {
    var number: Int32
    var session: Int
    var isOrphaned = false
}

struct Model {
    var processes: [MProc] = []
    var groups: [MGroup] = []
    /// By the number of its place: its number and its leader.
    var sessions: [(number: Int32, leader: Int?)] = []
    var sent: [Sent] = []
    var told: [Sent] = []

    var live: [Int] { processes.indices.filter { !processes[$0].isGone } }
    func members(_ group: Int) -> [Int] { live.filter { processes[$0].group == group } }
    func children(_ member: Int) -> [Int] { live.filter { $0 != 0 && processes[$0].parent == member } }
    func orphans(_ member: Int) -> [Int] { live.filter { processes[$0].orphanOf == member } }
    func liveGroup(numbered number: Int32) -> Int? {
        groups.indices.first { groups[$0].number == number && !members($0).isEmpty }
    }
    func process(numbered number: Int32) -> Int? { live.first { processes[$0].number == number } }
    func session(_ member: Int) -> Int { groups[processes[member].group].session }

    // MARK: Job control

    /// `jobc_parent`.
    func jobParent(_ member: Int, exiting: Int? = nil) -> Int {
        var above = processes[member].real
        if above == 0 || above == exiting || !processes[above].isZombie { return above }
        repeat {
            above = processes[above].reaper
        } while processes[above].reaper != above && processes[above].isZombie
        return above
    }
    /// `isjobproc`.
    func isJob(_ parent: Int, _ group: Int) -> Bool {
        processes[parent].group != group && session(parent) == groups[group].session
    }
    /// `pgrp_calc_jobc`.
    func count(_ group: Int) -> Int {
        members(group).filter { $0 != 0 && !processes[$0].isZombie && isJob(jobParent($0), group) }.count
    }

    /// `orphanpg`.
    mutating func orphan(_ group: Int) {
        groups[group].isOrphaned = true
        if !members(group).contains(where: { processes[$0].isStopped }) { return }
        for member in members(group) {
            signal(1, member)
            signal(19, member)
        }
    }
    mutating func signal(_ number: Int32, _ to: Int) {
        sent.append(Sent(signal: number, to: to))
        if number == 19 || number == 9 { processes[to].isStopped = false }
    }
    mutating func tell(_ child: Int) { told.append(Sent(signal: processes[child].number, to: processes[child].parent)) }

    // MARK: Fork

    mutating func fork(_ parent: Int, number: Int32, noWait: Bool) -> Int {
        let p = processes[parent]
        let reaper = noWait || !p.isReaper ? p.reaper : parent
        let above = noWait ? reaper : parent
        let subtree = reaper == parent && p.number != 1 ? number : p.subtree
        processes.append(MProc(
            number: number, parent: above, real: above, reaper: reaper, group: p.group, subtree: subtree, user: p.user))
        return processes.count - 1
    }

    // MARK: Parents

    /// `proc_reparent`.
    mutating func reparent(_ child: Int, to next: Int, asReal: Bool) {
        let old = processes[child].parent
        if old == next { return }
        processes[child].orphanOf = nil
        if processes[child].debugger != nil && processes[child].real != next { processes[child].orphanOf = old }
        processes[child].parent = next
        if asReal { processes[child].real = next }
    }

    // MARK: Exit

    mutating func exit(_ p: Int, status: Int32, usage: UInt64) {
        processes[p].status = status
        if let session = sessions.indices.first(where: { sessions[$0].leader == p }) { sessions[session].leader = nil }
        // `fixjobc_kill`.
        processes[p].isZombie = true
        let own = processes[p].group
        if isJob(jobParent(p), own) && count(own) == 0 { orphan(own) }
        for child in children(p) {
            let group = processes[child].group
            if count(group) == 0 {
                if jobParent(child, exiting: p) == p && isJob(p, group) { orphan(group) }
            } else {
                groups[group].isOrphaned = false
            }
        }
        for child in orphans(p) {
            let group = processes[child].group
            if count(group) == 0 {
                if isJob(p, group) { orphan(group) }
            } else {
                groups[group].isOrphaned = false
            }
        }
        for child in children(p) {
            let reaper = processes[child].reaper
            if processes[child].debugger == nil {
                reparent(child, to: reaper, asReal: true)
                if reaper != p && processes[child].isZombie { tell(child) }
            } else {
                processes[child].debugger = nil
                let real = processes[child].real
                reparent(child, to: real == p ? reaper : real, asReal: true)
                signal(9, child)
            }
        }
        for child in orphans(p) {
            processes[child].orphanOf = nil
            processes[child].real = processes[child].reaper
        }
        processes[p].usage = usage
        processes[p].debugger = nil
        let parent = processes[p].parent
        if processes[parent].ignoresChildren { reparent(p, to: processes[p].reaper, asReal: true) }
        tell(p)
    }

    // MARK: Collection

    mutating func collect(_ child: Int) {
        let parent = processes[child].parent, real = processes[child].real
        if parent != real {
            reparent(child, to: real, asReal: false)
            tell(child)
            return
        }
        processes[parent].childrensUsage += processes[child].usage + processes[child].childrensUsage
        abandon(child, isCollected: true)
        processes[child].orphanOf = nil
        processes[child].isGone = true
    }

    /// `reaper_abandon_children`, and the `SIGCHLD` about zombies that the design adds.
    mutating func abandon(_ p: Int, isCollected: Bool) {
        if !processes[p].isReaper { return }
        let above = processes[p].reaper
        for other in live where other != p && processes[other].reaper == p {
            let adopt = processes[other].parent != p && processes[other].real == p
                && (isCollected || processes[other].orphanOf == nil)
            processes[other].reaper = above
            processes[other].subtree = processes[p].subtree
            if isCollected && processes[other].parent == p {
                reparent(other, to: above, asReal: true)
                if processes[other].isZombie { tell(other) }
            } else if adopt {
                processes[other].orphanOf = nil
                processes[other].real = above
                if processes[other].parent != above && processes[other].debugger != nil { processes[other].orphanOf = above }
            }
        }
        processes[p].isReaper = false
    }

    // MARK: Groups

    /// `doenterpgrp`.
    mutating func move(_ p: Int, to group: Int) {
        let old = processes[p].group
        let parent = jobParent(p)
        if isJob(parent, old) && count(old) == 1 { orphan(old) }
        processes[p].group = group
        if isJob(parent, group) { groups[group].isOrphaned = false }
    }

    // MARK: Ids

    /// Whether any of the four marks is on `number`: stock's four bitmaps.
    func isTaken(_ number: Int32) -> Bool {
        let groupsWith = groups.indices.filter { !members($0).isEmpty }
        return live.contains { processes[$0].number == number || processes[$0].subtree == number }
            || groupsWith.contains { groups[$0].number == number }
            || groupsWith.contains { sessions[groups[$0].session].number == number }
    }

    /// `fork_findpid`, without `randompid`.
    func nextNumber(after last: Int32, limit: Int32) -> Int32? {
        var at = last + 1
        for _ in 0..<(2 * limit) {
            if at >= limit { at = 2 }
            if !isTaken(at) { return at }
            at += 1
        }
        return nil
    }
}
