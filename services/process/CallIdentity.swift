// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Vfs

// Who a process is, what it may use and how it is scheduled, for the calls that change them
// (sys/kern/kern_prot.c and kern_resource.c).

/// What no process gets more of. `data` and `stack` are stock's `MAXDSIZ` and `MAXSSIZ` of
/// the ISA; the other two are as on a machine with 32768 `kern.maxfiles` and the usual
/// `kern.maxproc`.
public var limitCeilings: Limits.Ceilings {
    #if arch(x86_64)
    Limits.Ceilings(data: 32 << 30, stack: 512 << 20, openFiles: 29491, processes: 5547)
    #else
    Limits.Ceilings(data: 1 << 30, stack: 1 << 30, openFiles: 29491, processes: 5547)
    #endif
}

extension Caller {
    /// Puts what `change` makes of the process's credential in its place. A change of an
    /// identity marks the process (`P_SUGID`), and with `marks` it is marked anyway, as by
    /// `setgroups`. A change of the real user moves the process from one user's count to the
    /// other's, past any limit, as stock's `change_ruid`.
    @inline(never) public borrowing func changeCredential(
        marks: Bool, _ context: inout Sleepable,
        _ change: (borrowing Credential) throws(Errno) -> Credential
    ) throws(Errno) {
        var places: Ref<UserPlaces>? = nil
        // Again when another thread has put one in meanwhile.
        while true {
            let old = process.object.state.withLock(&context) { state, _ in state.credential.share() }
            guard let made = Ref(try change(old.object)) else { throw .ENOMEM }
            var new: Ref<Credential>? = made.share()
            let user = made.object.realUser
            let isMarked = marks || !made.object.hasSameIdentities(as: old.object)
            if user != old.object.realUser && places == nil {
                places = Ref(UserPlaces(user: user))
                if places == nil { throw .ENOMEM }
            }
            var dropped: Ref<Credential>? = nil
            let isDone = processTree.value.withLock(&context) { tree, spinning -> Bool in
                let charged = process.object.links.withValue(&tree) { $0.chargedUser }
                if process.object.state.withLock(&spinning, { state, _ in state.credential.address }) != old.address {
                    return false
                }
                if let charged, charged != user {
                    do throws(Errno) {
                        if !(try tree.takeUserPlace(of: user, limit: .max, isPrivileged: true, new: &places)) {
                            return false
                        }
                    } catch {
                        panic("a place that needs no permission is refused")
                    }
                    tree.giveUserPlaceBack(of: charged)
                    process.object.links.withValue(&tree) { $0.chargedUser = user }
                }
                process.object.state.withLock(&spinning) { state, _ in
                    var mine = new.take()!
                    swap(&state.credential, &mine)
                    dropped = consume mine
                    if isMarked { state.hasChangedIdentity = true }
                    process.object.lentHasChanged(&state)
                }
                return true
            }
            _ = consume dropped
            if isDone { return }
        }
    }

    /// `setrlimit`, by the rules of `Limits`. `EPERM`, `ENOMEM`.
    @inline(never) public borrowing func setLimit(
        _ kind: Limits.Kind, to wanted: Limits.Limit, _ context: inout Sleepable
    ) throws(Errno) {
        while true {
            let old = process.object.state.withLock(&context) { state, _ in state.limits!.share() }
            let changed = try old.object.setting(
                kind, to: wanted, by: file.credential.object, ceilings: limitCeilings)
            guard let made = Ref(changed) else { throw .ENOMEM }
            var new: Ref<Limits>? = made.share()
            let isDone = replaceLimits(&new, ifStill: old.address, &context)
            // The old one, or the new one that was not taken: it ends without the lock.
            _ = consume new
            if !isDone { continue }
            if kind == .stack || kind == .addressSpace {
                space.object.setLimits(
                    stack: pages(made.object[.stack].current), addressSpace: pages(made.object[.addressSpace].current),
                    &context)
            }
            return
        }
    }

    /// Puts `new` in the place of the limits at `address`, if those are still there. `new`
    /// gets what was taken out.
    private borrowing func replaceLimits(
        _ new: inout Ref<Limits>?, ifStill address: UInt, _ context: inout Sleepable
    ) -> Bool {
        process.object.state.withLock(&context) { state, _ -> Bool in
            let now = state.limits?.address
            if now != address { return false }
            swap(&state.limits, &new)
            process.object.lentHasChanged(&state)
            return true
        }
    }

    private func pages(_ bytes: UInt64) -> UInt64 { bytes >= Limits.Limit.none ? .max : bytes >> 12 }

    /// The processes that are counted for `user`: `RLIMIT_NPROC`'s use.
    public borrowing func processCount(of user: UInt32, _ context: inout Sleepable) -> UInt64 {
        processTree.value.withLock(&context) { tree, _ in tree.processCount(of: user) }
    }

    /// What the children that this process has waited for have used.
    public borrowing func childrensUsage(_ context: inout Sleepable) -> ResourceUsage {
        processTree.value.withLock(&context) { tree, _ in
            tree.childrensUsage(of: ProcessRef(process, &tree))
        }
    }

    /// `getlogin`: the session's, and zeros.
    public borrowing func loginName(_ context: inout Sleepable) -> InlineArray<33, UInt8> {
        var name = InlineArray<33, UInt8>(repeating: 0)
        processTree.value.withLock(&context) { tree, _ in
            guard let group = tree.group(of: ProcessRef(process, &tree)) else { return }
            tree.session(of: group).withObject(&tree) { session, tree in
                session.login.withValue(&tree) { name = $0 }
            }
        }
        return name
    }

    /// `setlogin`, once the caller may: `name` ends with a zero.
    public borrowing func setLoginName(_ name: InlineArray<33, UInt8>, _ context: inout Sleepable) {
        processTree.value.withLock(&context) { tree, _ in
            guard let group = tree.group(of: ProcessRef(process, &tree)) else { return }
            tree.session(of: group).withObject(&tree) { session, tree in
                session.login.withValue(&tree) { $0 = name }
            }
        }
    }

    // MARK: Priorities

    /// The processes that `getpriority` and `setpriority` mean: of `PRIO_PROCESS` (0) one,
    /// of `PRIO_PGRP` (1) a group, of `PRIO_USER` (2) an effective user. Each that fits is
    /// given to `body`. `EINVAL` for another kind.
    private borrowing func forPriority(
        _ which: Int32, _ who: Int32, _ tree: inout ProcessTree, _ spinning: inout Spinning,
        _ body: (ProcessRef, inout ProcessTree, inout Spinning) -> Void
    ) throws(Errno) {
        let caller = ProcessRef(process, &tree)
        switch which {
        case 0:
            if who == 0 {
                body(caller, &tree, &spinning)
            } else if who > 0, let found = tree.process(numbered: who), tree.stage(of: found) == .alive {
                body(found, &tree, &spinning)
            }
        case 1:
            let wanted: Int32
            if who != 0 {
                wanted = who
            } else {
                guard let own = tree.group(of: caller) else { return }
                wanted = tree.number(ofGroup: own)
            }
            var at = tree.firstProcess()
            while let member = at {
                if tree.stage(of: member) == .alive, let group = tree.group(of: member),
                   tree.number(ofGroup: group) == wanted, tree.hidden(member, from: caller, &spinning) == nil {
                    body(member, &tree, &spinning)
                }
                at = tree.process(after: member)
            }
        case 2:
            let wanted = who == 0 ? file.credential.object.user : UInt32(bitPattern: who)
            var at = tree.firstProcess()
            while let member = at {
                if tree.stage(of: member) == .alive, tree.users(of: member, &spinning).user == wanted,
                   tree.hidden(member, from: caller, &spinning) == nil {
                    body(member, &tree, &spinning)
                }
                at = tree.process(after: member)
            }
        default:
            throw .EINVAL
        }
    }

    /// `getpriority`: the lowest nice value of those that are meant. `EINVAL`, `ESRCH`.
    @inline(never) public borrowing func priority(
        _ which: Int32, _ who: Int32, _ context: inout Sleepable
    ) throws(Errno) -> Int32 {
        var lowest: Int32? = nil
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            try forPriority(which, who, &tree, &spinning) { member, tree, spinning in
                if member != caller && tree.hidden(member, from: caller, &spinning) != nil { return }
                let nice = tree.withSignals(of: member, &spinning) { _, state, _ in Int32(state.nice) }
                lowest = min(nice, lowest ?? Int32.max)
            }
        }
        guard let lowest else { throw .ESRCH }
        return lowest
    }

    /// `setpriority`, with stock's `donice` for each: the last one's answer is the call's.
    /// `EINVAL`, `ESRCH`, `EPERM`, `EACCES`.
    @inline(never) public borrowing func setPriority(
        _ which: Int32, _ who: Int32, _ wanted: Int32, _ context: inout Sleepable
    ) throws(Errno) {
        let nice = Int8(min(max(wanted, -20), 20))
        let mayRaise = file.credential.object.mayUse(.PRIV_SCHED_SETPRIORITY)
        var isFound = false
        var answer: Errno? = nil
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            try forPriority(which, who, &tree, &spinning) { member, tree, spinning in
                isFound = true
                if let refused = tree.unschedulable(member, by: caller, &spinning) {
                    answer = refused
                    return
                }
                answer = tree.withSignals(of: member, &spinning) { _, state, _ -> Errno? in
                    if nice < state.nice && !mayRaise { return .EACCES }
                    state.nice = nice
                    return nil
                }
            }
        }
        if let answer { throw answer }
        if !isFound { throw .ESRCH }
    }
}
