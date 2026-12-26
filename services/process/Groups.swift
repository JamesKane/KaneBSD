// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals

// The calls on groups and sessions, and `kill`, for the running process: they take the tree's
// lock and allocate before it. What they do is in GroupSteps.swift.

/// Stock's capability mode lets a process name only itself. `ECAPMODE`.
private func checkName(
    _ pid: Int32, by process: borrowing Ref<Process>, _ spinning: inout Spinning
) throws(Errno) {
    if pid == process.object.id { return }
    if process.object.state.withLock(&spinning, { state, _ in state.credential.object.isInCapabilityMode }) {
        throw .ECAPMODE
    }
}

/// `setsid`. Returns the new session's number. `EPERM`, `ENOMEM`.
@inline(never) public func startSession(
    of process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Int32 {
    let number = process.object.id
    guard let session = Ref(Session(id: number)), let group = Ref(ProcessGroup(id: number, session: session.share()))
    else { throw .ENOMEM }
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        let member = ProcessRef(process, &tree)
        var login = InlineArray<33, UInt8>(repeating: 0)
        if let old = tree.group(of: member) {
            tree.session(of: old).withObject(&tree) { old, tree in old.login.withValue(&tree) { login = $0 } }
        }
        try tree.startSession(member, GroupRef(group, &tree), SessionRef(session, &tree), &spinning)
        session.object.login.withValue(&tree) { $0 = login }
    }
    return number
}

/// `setpgid`, by `process`. 0 stands for itself, and for the group with the target's number.
/// `EINVAL`, `ESRCH`, `EPERM`, `EACCES`, `ENOMEM`.
@inline(never) public func setProcessGroup(
    by process: borrowing Ref<Process>, of pid: Int32, to wanted: Int32, _ context: inout Sleepable
) throws(Errno) {
    if wanted < 0 { throw .EINVAL }
    let number = pid == 0 ? process.object.id : pid
    // A new group needs memory, which is made outside of the lock for the caller's session.
    // Another thread may call `setsid` meanwhile.
    var isDone = false
    while !isDone {
        var session: Ref<Session>? = nil
        processTree.value.withLock(&context) { tree, _ in
            session = process.object.links.withValue(&tree) { $0.group?.object.session.share() }
        }
        guard let session = session.take() else { throw .EPERM }
        guard let group = Ref(ProcessGroup(id: number, session: session.share())) else { throw .ENOMEM }
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            guard let own = tree.group(of: caller),
                  tree.session(of: own) == SessionRef(session, &tree) else { return }
            var target = caller
            if number != process.object.id { target = try tree.childToMove(number, by: caller, &spinning) }
            try tree.setGroup(
                of: target, to: wanted == 0 ? number : wanted, by: caller, new: GroupRef(group, &tree), &spinning)
            isDone = true
        }
    }
}

/// The process that `getpgid` and `getsid` ask about, also a zombie: `ESRCH`, `ECAPMODE`.
private func asked(
    _ pid: Int32, by process: borrowing Ref<Process>, _ tree: inout ProcessTree, _ spinning: inout Spinning
) throws(Errno) -> ProcessRef {
    let caller = ProcessRef(process, &tree)
    if pid == 0 { return caller }
    try checkName(pid, by: process, &spinning)
    guard pid > 0, let target = tree.process(numbered: pid) else { throw .ESRCH }
    if let hidden = tree.hidden(target, from: caller, &spinning) { throw hidden }
    return target
}

/// `getpgid`.
@inline(never) public func processGroup(
    of pid: Int32, for process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Int32 {
    var number: Int32 = 0
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        let target = try asked(pid, by: process, &tree, &spinning)
        guard let group = tree.group(of: target) else { throw .ESRCH }
        number = tree.number(ofGroup: group)
    }
    return number
}

/// `getsid`.
@inline(never) public func sessionNumber(
    of pid: Int32, for process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Int32 {
    var number: Int32 = 0
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        let target = try asked(pid, by: process, &tree, &spinning)
        guard let group = tree.group(of: target) else { throw .ESRCH }
        number = tree.number(ofSession: tree.session(of: group))
    }
    return number
}

/// `kill`, by `process`: to the process `pid`, to all with -1, to its own group with 0, and
/// else to the group `-pid`. `signal` 0 asks only for permission. `ECAPMODE`, `EINVAL`,
/// `ESRCH`, `EPERM`.
@inline(never) public func sendSignal(
    _ signal: Int32, to pid: Int32, from process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) {
    try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
        try checkName(pid, by: process, &spinning)
        try tree.kill(pid, number: signal, by: ProcessRef(process, &tree), &spinning)
    }
}

/// The tree's part of `tcsetpgrp`: the group, for the terminal to keep. `EPERM`.
@inline(never) public func foregroundGroup(
    _ number: Int32, for process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Ref<ProcessGroup> {
    var found: Ref<ProcessGroup>? = nil
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
        let caller = ProcessRef(process, &tree)
        found = try tree.foregroundGroup(number, for: caller).reference(&tree)
    }
    guard let group = found.take() else { throw .EPERM }
    return group
}

/// A signal from the terminal to a group that it has kept: nothing if the group has no member.
@inline(never) public func signalGroup(
    _ group: borrowing Ref<ProcessGroup>, _ info: SignalInfo, _ context: inout Sleepable
) {
    processTree.value.withLock(&context) { tree, spinning in
        tree.signalAll(of: GroupRef(group, &tree), info, &spinning)
    }
}
