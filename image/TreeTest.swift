// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Synchronization
import TmpFs
import Vfs

// The tree of processes (docs/lld/process-lifecycle.md) with threads of the kernel's own,
// one for each process, on all CPUs: they fork, wait, signal and exit with the kernel's own
// operations, all but fork and exit themselves, which come later and are played here. Process
// 0 and process 1 are made once and stay: the tree cannot lose them. The rules have their
// tests against a model in services/process, and the races their models in check/Models.

private struct Random {
    var state: UInt64
    mutating func below(_ limit: UInt64) -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (state >> 33) % limit
    }
}

private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.now() &+ platform.value.frequency / 1000 * count }

private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

/// What all the processes of a test count.
private struct Counts: Counted, ~Copyable {
    let references = RefCount()
    let forked = Atomic<Int>(0)
    let collected = Atomic<Int>(0)
    /// Processes of the fork bomb that have not ended.
    let living = Atomic<Int>(0)
    let isWrong = Atomic<Bool>(false)

    func expect(_ isRight: Bool, _ what: StaticString) {
        if isRight { return }
        // Relaxed: read after all the threads are gone.
        isWrong.store(true, ordering: .relaxed)
        log("    wrong: \(what)")
    }
}

// MARK: Fork and exit, played

/// A process that is *making*, for `commitFork` or `enterFirstProcess`.
@inline(never) private func makeProcess(
    _ number: Int32, parent serial: UInt64, _ group: consuming Ref<ProcessGroup>?, _ top: borrowing Use<Vnode>
) throws(Errno) -> Ref<Process> {
    guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: serial)) else { throw .ENOMEM }
    let links = ProcessLinks(parent: nil, reaper: nil, group: group)
    let made = try Process(id: number, childSignal: record, links: links) {
        (serial) throws(Errno) in try newState(serial, top)
    }
    guard let process = Ref(made) else { throw .ENOMEM }
    return process
}

private func isKilled(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    process.object.state.withLock(&context) { state, _ in state.signals.pending.set.contains(.kill) }
}

/// A number and all that the child is made of. `ENOMEM`, `EAGAIN`.
@inline(never) private func makeChild(
    of parent: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    var number: Int32 = 0
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in number = try tree.reserveId() }
    do throws(Errno) {
        return try makeProcess(number, parent: parent.object.serial, nil, top)
    } catch {
        processTree.value.withLock(&context) { tree, _ in tree.releaseId(number) }
        throw error
    }
}

/// Fork's steps in their order: the count is noted, then `SIGKILL` looked for, then all is
/// made, and then it is committed. Nil when a signal to the group came between, or the
/// parent is killed: the caller begins again. `ENOMEM`, `EAGAIN`.
@inline(never) private func fork(
    _ parent: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, noWait: Bool = false, _ context: inout Sleepable
) throws(Errno) -> Ref<Process>? {
    let noted = processTree.value.withLock(&context) { tree, spinning in
        tree.signalsNoted(by: ProcessRef(parent, &tree), &spinning)
    }
    if isKilled(parent, &context) { return nil }
    let child = try makeChild(of: parent, top, &context)
    let number = child.object.id
    let isMade = processTree.value.withLock(&context) { tree, spinning in
        let made = tree.commitFork(
            child, of: ProcessRef(parent, &tree), noted: noted, noWait: noWait, &spinning)
        if !made { tree.releaseId(number) }
        return made
    }
    if !isMade {
        empty(child, &context)
        return nil
    }
    return child
}

@inline(never) private func exit(_ process: borrowing Ref<Process>, _ code: Int32, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, spinning in
        tree.beginExit(ProcessRef(process, &tree), &spinning)
    }
    empty(process, &context)
    processTree.value.withLock(&context) { tree, spinning in
        tree.leaveAsZombie(
            ProcessRef(process, &tree), status: .exited(code), usage: ResourceUsage(), &spinning)
    }
}

/// One wait for any child. Nil with `ECHILD`.
@inline(never) private func wait(
    _ process: borrowing Ref<Process>, _ options: WaitOptions, _ counts: borrowing Ref<Counts>,
    _ context: inout Sleepable
) -> ChildReport? {
    var report = ChildReport()
    do throws(Failure) {
        let any = WaitSelection(kind: WaitSelection.allKind, id: 0)
        if !(try waitForChild(of: process, any, options, &report, &context)) { return ChildReport() }
    } catch {
        if case .errno(let number) = error, number == .ECHILD { return nil }
        counts.object.expect(false, "a wait fails")
        return nil
    }
    if report.code == .exited && !options.contains(.noWait) {
        _ = counts.object.collected.wrappingAdd(1, ordering: .relaxed)
    }
    return report
}

private func waitForAll(_ process: borrowing Ref<Process>, _ counts: borrowing Ref<Counts>, _ context: inout Sleepable) {
    while wait(process, .exited, counts, &context) != nil {}
}

// MARK: Processes with threads

private struct Job: Counted, ~Copyable {
    let references = RefCount()
    let process: Ref<Process>
    let top: Use<Vnode>
    let counts: Ref<Counts>
    let depth: Int
    let seed: UInt64
    let isBomb: Bool
}

/// A child of `parent` with a thread of its own. False when the fork must begin again.
@inline(never) private func start(
    _ job: borrowing Job, depth: Int, seed: UInt64, noWait: Bool, _ context: inout Sleepable
) throws(Errno) -> Bool {
    guard let child = try fork(job.process, job.top, noWait: noWait, &context) else { return false }
    _ = job.counts.object.forked.wrappingAdd(1, ordering: .relaxed)
    try run(child, job.top, job.counts, depth: depth, seed: seed, isBomb: job.isBomb, &context)
    return true
}

/// Its thread. Without memory for one, the process ends at once.
@inline(never) private func run(
    _ process: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>,
    depth: Int, seed: UInt64, isBomb: Bool, _ context: inout Sleepable
) throws(Errno) {
    let job = Job(
        process: process.share(), top: top.share(), counts: counts.share(), depth: depth, seed: seed, isBomb: isBomb)
    guard let made = Ref(job) else {
        exit(process, 1, &context)
        throw .ENOMEM
    }
    if isBomb { _ = counts.object.living.wrappingAdd(1, ordering: .relaxed) }
    _ = try spawn(Played.self, made, "process", priority: 120, &context)
}

private enum Played: ThreadBody {
    static func run(_ object: consuming Ref<Job>, _ context: inout Sleepable) {
        if object.object.isBomb {
            explodes(object.object, &context)
            // Before its exit: after that it may be collected, and the count looked at.
            _ = object.object.counts.object.living.wrappingSubtract(1, ordering: .releasing)
            exit(object.object.process, 9, &context)
        } else {
            lives(object.object, &context)
            exit(object.object.process, 0, &context)
        }
    }
}

/// A random life: groups, sessions, reapers, children, some of which it waits for.
@inline(never) private func lives(_ job: borrowing Job, _ context: inout Sleepable) {
    var random = Random(state: job.seed)
    let counts = job.counts.share()
    do throws(Errno) {
        switch random.below(6) {
        case 0: _ = try startSession(of: job.process, &context)
        case 1: try setProcessGroup(by: job.process, of: 0, to: 0, &context)
        case 2:
            try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
                try tree.acquireReaper(ProcessRef(job.process, &tree))
            }
        case 3:
            // A parent that does not want its zombies.
            try job.process.object.state.withLock(&context) { (state, _) throws(Errno) in
                _ = try state.signals.actions.set(
                    SignalAction(handler: 1, flags: .restart), for: .child, isFirstProcess: false)
            }
        default: break
        }
    } catch {
        // A group leader starts no session.
        counts.object.expect(error == .EPERM, "a process cannot lead")
    }
    if job.depth == 0 { return }
    let children = 1 + random.below(3)
    for _ in 0..<children {
        let noWait = random.below(8) == 0
        do throws(Errno) {
            while !(try start(job, depth: job.depth - 1, seed: random.below(1 << 40), noWait: noWait, &context)) {}
        } catch {
            counts.object.expect(false, "a fork fails")
        }
        if random.below(3) == 0 { _ = wait(job.process, .exited | .noHang, counts, &context) }
    }
    switch random.below(3) {
    case 0: waitForAll(job.process, counts, &context)
    case 1: _ = wait(job.process, .exited, counts, &context)
    default: break
    }
}

/// Forks without end, until `SIGKILL` finds it.
@inline(never) private func explodes(_ job: borrowing Job, _ context: inout Sleepable) {
    let deadline = milliseconds(5000)
    var random = Random(state: job.seed)
    while !isKilled(job.process, &context) {
        if platform.value.now() > deadline {
            job.counts.object.expect(false, "a signal to the group missed a process")
            return
        }
        if job.counts.object.living.load(ordering: .relaxed) < 48 {
            do throws(Errno) {
                _ = try start(job, depth: 0, seed: random.below(1 << 40), noWait: false, &context)
            } catch {
                job.counts.object.expect(false, "a fork of the bomb fails")
            }
        }
        sleepThread(until: milliseconds(1), &context)
    }
}

/// Families that exit while their children do, with `init` as the last reaper.
@inline(never) private func families(
    _ initial: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>, _ seed: UInt64,
    _ context: inout Sleepable
) throws(Errno) {
    for number in 0..<3 {
        guard let child = try fork(initial, top, &context) else { continue }
        _ = counts.object.forked.wrappingAdd(1, ordering: .relaxed)
        try run(child, top, counts, depth: 3, seed: seed &+ UInt64(number) &* 1013, isBomb: false, &context)
    }
    waitForAll(initial, counts, &context)
}

@inline(never) private func bomb(
    _ initial: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>, _ seed: UInt64,
    _ context: inout Sleepable
) throws(Errno) {
    guard let leader = try fork(initial, top, &context) else { return }
    _ = counts.object.forked.wrappingAdd(1, ordering: .relaxed)
    try setProcessGroup(by: leader, of: 0, to: 0, &context)
    let group = leader.object.id
    try run(leader, top, counts, depth: 0, seed: seed, isBomb: true, &context)
    sleepThread(until: milliseconds(10 + seed % 20), &context)
    try sendSignal(Signal.kill.rawValue, to: -group, from: initial, &context)
    waitForAll(initial, counts, &context)
    counts.object.expect(counts.object.living.load(ordering: .acquiring) == 0, "a process of the bomb is left")
}

// MARK: One after another

private func refusal(
    _ signal: Int32, to pid: Int32, from process: borrowing Ref<Process>, _ context: inout Sleepable
) -> Errno? {
    do throws(Errno) {
        try sendSignal(signal, to: pid, from: process, &context)
        return nil
    } catch {
        return error
    }
}

private func refusal(
    of process: borrowing Ref<Process>, moving pid: Int32, to group: Int32, _ context: inout Sleepable
) -> Errno? {
    do throws(Errno) {
        try setProcessGroup(by: process, of: pid, to: group, &context)
        return nil
    } catch {
        return error
    }
}

/// Gives it one thread that is parked, so that a stop that is sent to it finds it at rest:
/// the sender then takes the stop itself. `ENOMEM`.
@inline(never) private func park(_ process: borrowing Ref<Process>, _ context: inout Sleepable) throws(Errno) {
    guard let thread = Ref(ProgramThread(id: 100_000 + process.object.id, of: process.share(), mask: .none))
    else { throw .ENOMEM }
    process.object.state.withLock(&context) { state, _ in
        thread.object.share.withValue(&state) { $0.isParked = true }
        state.threads.first = thread.share()
        state.threads.count = 1
    }
}

/// The list's reference goes, as when the thread ends.
@inline(never) private func unpark(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    let listed = process.object.state.withLock(&context) { state, _ -> Ref<ProgramThread>? in
        state.threads.count = 0
        return state.threads.first.take()
    }
    _ = consume listed
}

/// Groups and sessions, permission, a stop and a continue, and a group that is orphaned with
/// a stopped member.
@inline(never) private func jobsAndSignals(
    _ initial: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>,
    _ context: inout Sleepable
) throws(Errno) {
    // A session of the shell's own: `init` is then no parent that holds the job's group.
    guard let shell = try fork(initial, top, &context) else { return }
    let leader = try startSession(of: shell, &context)
    guard let job = try fork(shell, top, &context) else { return }
    _ = counts.object.forked.wrappingAdd(2, ordering: .relaxed)
    let number = job.object.id
    counts.object.expect(refusal(of: shell, moving: number, to: -1, &context) == .EINVAL, "a negative group")
    counts.object.expect(refusal(of: shell, moving: 1, to: 1, &context) == .ESRCH, "init is no child of it")
    counts.object.expect(refusal(of: shell, moving: number, to: 77, &context) == .EPERM, "a group that is not")
    try setProcessGroup(by: shell, of: number, to: 0, &context)
    counts.object.expect(try processGroup(of: number, for: shell, &context) == number, "getpgid")
    counts.object.expect(try sessionNumber(of: number, for: shell, &context) == leader, "getsid")
    var isRefused = false
    do throws(Errno) { _ = try startSession(of: job, &context) } catch { isRefused = error == .EPERM }
    counts.object.expect(isRefused, "a group leader starts no session")
    counts.object.expect(
        try foregroundGroup(number, for: shell, &context).object.id == number, "the foreground group")

    counts.object.expect(refusal(999, to: number, from: shell, &context) == .EINVAL, "a signal that is not")
    counts.object.expect(refusal(15, to: 90_000, from: shell, &context) == .ESRCH, "a process that is not")
    counts.object.expect(refusal(15, to: -90_000, from: shell, &context) == .ESRCH, "a group that is not")

    try park(job, &context)
    try sendSignal(Signal.stop.rawValue, to: -number, from: shell, &context)
    var report = wait(shell, .stopped | .noHang | .noWait, counts, &context)
    counts.object.expect(report?.code == .stopped && report?.process == number, "a stop is seen")
    report = wait(shell, .stopped | .noHang, counts, &context)
    counts.object.expect(report?.code == .stopped, "a stop is left by WNOWAIT")
    report = wait(shell, .stopped | .noHang, counts, &context)
    counts.object.expect(report?.process == 0, "a stop is told once")
    try sendSignal(Signal.resume.rawValue, to: number, from: shell, &context)
    report = wait(shell, .continued | .noHang, counts, &context)
    counts.object.expect(report?.code == .continued, "a continue is seen")

    // The shell goes, and the stopped job's group is orphaned: SIGHUP and SIGCONT.
    try sendSignal(Signal.stop.rawValue, to: number, from: shell, &context)
    exit(shell, 0, &context)
    let isToldAndGoes = job.object.state.withLock(&context) { state, _ in
        state.signals.pending.set.contains(.hangup) && state.stopped == nil
    }
    counts.object.expect(isToldAndGoes, "a group that is orphaned is not told")
    report = wait(initial, .exited | .noWait, counts, &context)
    counts.object.expect(report?.process == shell.object.id, "init sees the shell")
    _ = wait(initial, .exited, counts, &context)
    unpark(job, &context)
    exit(job, 0, &context)
    waitForAll(initial, counts, &context)
}

@inline(never) private func othersMayNot(
    _ initial: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>,
    _ context: inout Sleepable
) throws(Errno) {
    guard let child = try fork(initial, top, &context) else { return }
    _ = counts.object.forked.wrappingAdd(1, ordering: .relaxed)
    var other = Ref(try Credential.root().settingAllUsers(real: 5, effective: 5, saved: 5))
    if other == nil { throw .ENOMEM }
    child.object.state.withLock(&context) { state, _ in
        if let mine = other.take() { state.credential = mine }
    }
    counts.object.expect(refusal(15, to: 1, from: child, &context) == .EPERM, "another's process is signalled")
    counts.object.expect(refusal(15, to: child.object.id, from: initial, &context) == nil, "root may not")
    exit(child, 0, &context)
    waitForAll(initial, counts, &context)
}

/// Each allocation of fork, `setsid` and `setpgid` fails once.
@inline(never) private func withoutMemory(
    _ initial: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>,
    _ context: inout Sleepable
) throws(Errno) {
    var failures = 0
    for number: UInt64 in 1...64 {
        let before = refusedAllocations()
        var made: Ref<Process>? = nil
        failAllocations(number)
        do throws(Errno) {
            made = try fork(initial, top, &context)
        } catch {
            counts.object.expect(error == .ENOMEM, "a fork without memory fails in another way")
            failures += 1
        }
        let isRefused = refusedAllocations() != before
        failAllocations(0)
        if let child = made.take() {
            _ = counts.object.forked.wrappingAdd(1, ordering: .relaxed)
            exit(child, 0, &context)
            waitForAll(initial, counts, &context)
            if !isRefused { break }
        }
    }
    counts.object.expect(failures > 2, "fork never lacked memory")
    guard let child = try fork(initial, top, &context) else { return }
    _ = counts.object.forked.wrappingAdd(1, ordering: .relaxed)
    failAllocations(1)
    counts.object.expect(refusal(of: child, moving: 0, to: 0, &context) == .ENOMEM, "setpgid without memory")
    failAllocations(1)
    var isRefused = false
    do throws(Errno) { _ = try startSession(of: child, &context) } catch { isRefused = error == .ENOMEM }
    failAllocations(0)
    counts.object.expect(isRefused, "setsid without memory")
    exit(child, 0, &context)
    waitForAll(initial, counts, &context)
}

@inline(never) private func round(
    _ initial: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ counts: borrowing Ref<Counts>, _ seed: UInt64,
    _ context: inout Sleepable
) throws(Errno) {
    try families(initial, top, counts, seed, &context)
    try bomb(initial, top, counts, seed, &context)
    try jobsAndSignals(initial, top, counts, &context)
    try othersMayNot(initial, top, counts, &context)
}

/// Process 0 and process 1, which stay.
@inline(never) private func firstProcesses(
    _ top: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    guard let session = Ref(Session(id: 0)), let group = Ref(ProcessGroup(id: 0, session: session.share()))
    else { throw .ENOMEM }
    let zero = try makeProcess(0, parent: 0, nil, top)
    processTree.value.withLock(&context) { tree, spinning in
        tree.enterFirstProcess(zero, group, &spinning)
    }
    empty(zero, &context)
    guard let initial = try fork(zero, top, &context) else { throw .EAGAIN }
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
        try tree.acquireReaper(ProcessRef(initial, &tree))
    }
    return initial
}

/// Waits until the threads and what they dropped are gone.
@inline(never) private func settle(_ context: inout Sleepable) {
    finishDropped(&context)
    while reapedThreads() < endedThreads() { sleepThread(until: milliseconds(1), &context) }
    finishDropped(&context)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testTree(seed: UInt64, _ context: inout Sleepable) {
    do throws(Errno) {
        let mount = try mountTmpFs(Options(), on: nil, number: 91, &context)
        let top = try tmpFsRoot(mount.object, &context)
        guard let counts = Ref(Counts()) else { throw .ENOMEM }
        let others = processTree.value.withLock(&context) { tree, _ in tree.count }
        let initial = try firstProcesses(top, &context)
        // Twice to fill what stays, such as the zones' pages and the caches of stacks.
        try round(initial, top, counts, seed, &context)
        try round(initial, top, counts, seed, &context)
        settle(&context)
        let before = outstanding()
        for number: UInt64 in 1...6 { try round(initial, top, counts, seed &+ number &* 7919, &context) }
        try withoutMemory(initial, top, counts, &context)
        let forked = counts.object.forked.load(ordering: .relaxed)
        let collected = counts.object.collected.load(ordering: .relaxed)
        report("processes fork, wait and exit on all CPUs", !counts.object.isWrong.load(ordering: .relaxed))
        report("each process is collected once", forked == collected && forked > 100)
        var after = before
        for _ in 0..<200 {
            settle(&context)
            after = outstanding()
            if after.frames <= before.frames && after.items <= before.items { break }
            sleepThread(until: milliseconds(10), &context)
        }
        let left = processTree.value.withLock(&context) { tree, _ in tree.count }
        let isClean = left == others + 2 && after.frames <= before.frames && after.items <= before.items
        report("nothing is left of the processes", isClean)
        if !isClean {
            log("    left \(left - others), frames \(before.frames) \(after.frames), items \(before.items) \(after.items)")
        }
        empty(initial, &context)
        top.end(&context)
        finishDropped(&context)
        try removeMount(mount, isForced: true, &context)
    } catch {
        log("    error \(error.rawValue)")
        report("the tree of processes", false)
    }
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
