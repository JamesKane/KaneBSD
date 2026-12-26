// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Synchronization

// `fork`, `vfork`, exit and `wait` (docs/lld/process-lifecycle.md) with real threads that
// stand for programs, on all CPUs: they fork and exit with the kernel's own operations, and
// their children are threads that fork made. The races have their models in check/Models.
// UserModeTest.swift has a program that forks in user mode.
//
// A process that stays when it should end ends the boot with a panic.

/// The numbers from here on are of the threads of this test, those that fork makes included.
var firstOfForkTest: Int32 { 7000 }

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

/// What a forked thread is to do.
private enum Part: UInt64 {
    /// Looks at what it got, and exits with 3.
    case look = 1
    /// Sleeps, says that it ran, and exits.
    case late
    /// Runs until it is let go, or killed.
    case hold
    /// Exits at once.
    case leave
    /// Forks some of its own, waits for some, and exits.
    case grow
}

/// What the actor does, the thread of a process that the test made.
private enum Act: UInt64 {
    case options = 1, vfork, held, memory, limits, group, forker, leaver, ender, grow
}

private struct Shared: ~Copyable {
    let part = Atomic<UInt64>(0)
    let options = Atomic<UInt32>(0)
    let wrong = Atomic<UInt64>(0)
    let ran = Atomic<UInt64>(0)
    let letGo = Atomic<Bool>(false)
    let budget = Atomic<Int>(0)
    let seed = Atomic<UInt64>(1)
    let parentSpace = Atomic<UInt64>(0)
    let parentFiles = Atomic<UInt64>(0)
    // What has happened, so that a run which did none of one of these says nothing.
    let forks = Atomic<UInt64>(0)
    let exits = Atomic<UInt64>(0)
    let collected = Atomic<UInt64>(0)
    let restarts = Atomic<UInt64>(0)
    let refusals = Atomic<UInt64>(0)
}

private let shared = Late<Shared>()

private func wrong(_ bit: UInt64) { shared.value.wrong.bitwiseOr(1 << bit, ordering: .relaxed) }

private func count(_ counter: borrowing Atomic<UInt64>) { counter.wrappingAdd(1, ordering: .relaxed) }

private func random(_ limit: UInt64) -> UInt64 {
    var value = shared.value.seed.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).newValue
    value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
    value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
    return (value ^ value >> 31) % limit
}

private func microseconds(_ count: UInt64) -> UInt64 {
    platform.value.now() &+ platform.value.frequency / 1_000_000 * count
}

private func pause(_ length: UInt64, _ context: inout Sleepable) {
    sleepThread(until: microseconds(length), &context)
}

// MARK: The format's hooks

/// Each exit is seen by the thread that did it: the process's last, and a zombie by then, or
/// already collected.
func forkReleased(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let stage = thread.process.object.stage
    // A thread that ends while the process stays has not exited.
    if stage == .alive { return }
    let isAlone = thread.locked(&context) { state, name, _ in
        state.isAlone(name) && state.gathering == nil && state.space == nil && state.files == nil
    }
    if !isAlone || stage == .exiting { wrong(0) }
    count(shared.value.exits)
}

func forkDelivered() {}

// MARK: The children

private enum Child: ForkedThread {
    static func run(_ context: inout Sleepable) {
        _ = programs.value.withCurrent { thread -> Void in play(thread, &context) }
    }
}

/// The way back, until it says that the thread has ended all it had.
private func leaveProcess(_ thread: borrowing ProgramThread, _ status: ExitStatus, _ context: inout Sleepable) {
    thread.endProcess(status, &context)
    while thread.returnToUser(&context) != .neverAgain {}
}

/// A way back if there is anything to look at. True when the thread has ended.
private func isOver(_ thread: borrowing ProgramThread, _ context: inout Sleepable) -> Bool {
    while ownAttention() != .none {
        if thread.returnToUser(&context) == .neverAgain { return true }
    }
    return false
}

@inline(never) private func play(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    if isOver(thread, &context) { return }
    switch Part(rawValue: shared.value.part.load(ordering: .relaxed))! {
    case .look:
        look(thread, &context)
        leaveProcess(thread, .exited(3), &context)
    case .late:
        pause(3000, &context)
        shared.value.ran.wrappingAdd(1, ordering: .releasing)
        leaveProcess(thread, .exited(0), &context)
    case .hold:
        while !shared.value.letGo.load(ordering: .acquiring) {
            if isOver(thread, &context) { return }
            pause(100, &context)
        }
        leaveProcess(thread, .exited(0), &context)
    case .leave:
        leaveProcess(thread, .exited(0), &context)
    case .grow:
        if grow(thread, &context) { return }
        leaveProcess(thread, .exited(0), &context)
    }
}

/// What the child has of its parent, by the options that it was made with.
@inline(never) private func look(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let options = ForkOptions(rawValue: shared.value.options.load(ordering: .relaxed))
    var space: UInt64 = 0, files: UInt64 = 0
    var isCaught = false, isMasked = false, isBorrowing = false, isAlone = false
    thread.locked(&context) { state, name, _ in
        space = UInt64(state.space?.objectAddress ?? 0)
        files = UInt64(state.files?.objectAddress ?? 0)
        isCaught = state.signals.actions[.user1].handler == 0x1000
        let mask = state.standing(of: name).mask
        isMasked = mask.contains(.user2) && !mask.contains(.user1)
        isBorrowing = state.isBorrowing
        isAlone = state.isAlone(name)
    }
    let isShared = options.contains(.shareMemory)
    if (space == shared.value.parentSpace.load(ordering: .relaxed)) != isShared { wrong(1) }
    let isSameTable = !options.contains(.copyDescriptors) && !options.contains(.cleanDescriptors)
    if (files == shared.value.parentFiles.load(ordering: .relaxed)) != isSameTable { wrong(2) }
    if isCaught == options.contains(.dropCaught) { wrong(3) }
    if !isMasked || !isAlone || isBorrowing != options.contains(.parentWaits) { wrong(4) }
    if thread.process.object.id <= 1 { wrong(5) }
}

/// Some children of its own, each way, and the wait for some of them. Those that are left go
/// to process 1. True when the thread has ended.
@inline(never) private func grow(_ thread: borrowing ProgramThread, _ context: inout Sleepable) -> Bool {
    for _ in 0..<random(4) {
        if shared.value.budget.wrappingSubtract(1, ordering: .relaxed).oldValue <= 0 { break }
        let options: ForkOptions = switch random(4) {
        case 0: .vfork
        case 1: .fork | .noWait
        default: .fork
        }
        _ = forkOnce(thread, options, &context)
        if isOver(thread, &context) { return true }
    }
    while random(3) != 0 {
        if !waitOne(thread, random(2) == 0 ? .noHang : .none, &context) { break }
    }
    return isOver(thread, &context)
}

// MARK: What an actor and a child do

/// `fork` as a program calls it: a restart is made again. 0 when it is refused, or the
/// thread has ended.
private func forkOnce(_ thread: borrowing ProgramThread, _ options: ForkOptions, _ context: inout Sleepable) -> Int32 {
    while true {
        do throws(Failure) {
            let number = try forkProcess(thread, options, running: Child.self, &context)
            count(shared.value.forks)
            return number
        } catch {
            if case .interrupted(let restart) = error {
                if !restart { wrong(6) }
                count(shared.value.restarts)
            } else {
                return 0
            }
        }
        // Its end stays asked for, so the caller sees it again.
        while ownAttention() != .none {
            if ownAttention().contains(.end) { return 0 }
            _ = thread.returnToUser(&context)
        }
    }
}

/// `wait4(-1)`. False when there is nothing to take: no child, `WNOHANG` found none, or the
/// wait was interrupted.
private func waitOne(_ thread: borrowing ProgramThread, _ options: WaitOptions, _ context: inout Sleepable) -> Bool {
    var report = ChildReport()
    do throws(Failure) {
        let any = WaitSelection(kind: WaitSelection.allKind, id: 0)
        if !(try waitForChild(of: thread.process, any, options | .exited, &report, &context)) { return false }
    } catch {
        return false
    }
    count(shared.value.collected)
    return true
}

/// The next zombie of its children, which it waits for: the report, or one of zeros.
private func waitFor(_ thread: borrowing ProgramThread, _ number: Int32, _ context: inout Sleepable) -> ChildReport {
    var report = ChildReport()
    do throws(Failure) {
        let one = WaitSelection(kind: WaitSelection.processKind, id: Int64(number))
        if !(try waitForChild(of: thread.process, one, .exited, &report, &context)) { return ChildReport() }
    } catch {
        return ChildReport()
    }
    count(shared.value.collected)
    return report
}

// MARK: The actor

private struct Script: Counted, ~Copyable {
    let references = RefCount()
    let thread: Ref<ProgramThread>
    let act: Act
}

private enum Actor: ThreadBody {
    static func run(_ object: consuming Ref<Script>, _ context: inout Sleepable) {
        let act = object.object.act
        programs.value.give(object.object.thread.share())
        _ = consume object
        _ = programs.value.withCurrent { thread -> Void in
            thread.startRunning(&context)
            do throws(Errno) {
                giveUserRegisters(try UserRegisters())
            } catch {
                panic("no registers for a test")
            }
            perform(thread, act, &context)
        }
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }
}

@inline(never) private func perform(_ thread: borrowing ProgramThread, _ act: Act, _ context: inout Sleepable) {
    if isOver(thread, &context) { return }
    switch act {
    case .options: tryOptions(thread, &context)
    case .vfork: tryVfork(thread, &context)
    case .held: tryHeld(thread, &context)
    case .memory: tryWithoutMemory(thread, &context)
    case .limits: tryLimits(thread, &context)
    // These end by a way back of their own.
    case .group: if fill(thread, &context) { return }
    case .forker: if forkAndForget(thread, &context) { return }
    case .grow: if grow(thread, &context) { return }
    case .leaver:
        pause(random(2000), &context)
        thread.endProcess(.exited(7), &context)
    case .ender:
        // Until the other thread is in its `vfork`.
        while !hasChild(thread.process, &context) { pause(100, &context) }
        pause(2000, &context)
        thread.endProcess(.exited(7), &context)
    }
    if isOver(thread, &context) { return }
    leaveProcess(thread, .exited(0), &context)
}

private func play(_ part: Part, _ options: ForkOptions = .fork) {
    shared.value.part.store(part.rawValue, ordering: .relaxed)
    shared.value.options.store(options.rawValue, ordering: .relaxed)
}

/// Each way to ask, and what the child gets of it.
@inline(never) private func tryOptions(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    thread.locked(&context) { state, name, spinning in
        state.changeMask(of: name, to: SignalSet(.user2), &spinning)
        shared.value.parentSpace.store(UInt64(state.space?.objectAddress ?? 0), ordering: .relaxed)
        shared.value.parentFiles.store(UInt64(state.files?.objectAddress ?? 0), ordering: .relaxed)
    }
    let ways: InlineArray<6, ForkOptions> = [
        .fork, .vfork, .spawn, .none, .shareMemory, .cleanDescriptors,
    ]
    for index in 0..<6 {
        play(.look, ways[index])
        let number = forkOnce(thread, ways[index], &context)
        let report = waitFor(thread, number, &context)
        if number <= 1 || report.process != number || report.status != 3 << 8 || report.value != 3 { wrong(8) }
    }
    // `RFNOWAIT`: it is process 1's from the start.
    play(.look, .fork | .noWait)
    let number = forkOnce(thread, .fork | .noWait, &context)
    if number <= 1 || waitFor(thread, number, &context).process != 0 { wrong(9) }
}

/// The parent goes on only when the child has given the memory back, and finds it a zombie.
@inline(never) private func tryVfork(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    play(.late, .vfork)
    for _ in 0..<5 {
        let before = shared.value.ran.load(ordering: .relaxed)
        let number = forkOnce(thread, .vfork, &context)
        if shared.value.ran.load(ordering: .acquiring) != before + 1 { wrong(10) }
        var report = ChildReport()
        var isThere = false
        do throws(Failure) {
            let one = WaitSelection(kind: WaitSelection.processKind, id: Int64(number))
            isThere = try waitForChild(of: thread.process, one, .exited | .noHang, &report, &context)
        } catch {}
        if !isThere { wrong(11) } else { count(shared.value.collected) }
    }
}

/// The test kills it, or another of its threads exits, while it waits for the child's memory.
@inline(never) private func tryHeld(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    _ = forkOnce(thread, .vfork, &context)
    // No signal ends the wait: it is here because the child has given the memory back, or
    // because its end is asked for.
    if !shared.value.letGo.load(ordering: .acquiring) && !ownAttention().contains(.end) { wrong(12) }
}

private func hasChild(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    processTree.value.withLock(&context) { tree, _ in process.object.links.withValue(&tree) { $0.firstChild != nil } }
}

/// Every allocation that fork makes fails in turn, and leaves nothing.
@inline(never) private func tryWithoutMemory(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    play(.leave)
    let ways: InlineArray<2, ForkOptions> = [.fork, .vfork]
    for index in 0..<2 {
        // Once to fill what stays.
        _ = waitFor(thread, forkOnce(thread, ways[index], &context), &context)
        let processes = processTree.value.withLock(&context) { tree, _ in tree.count }
        let before = settled(&context)
        var number: UInt64 = 0
        var made: Int32 = 0
        while made == 0 && number < 200 {
            number += 1
            failAllocations(number)
            do throws(Failure) {
                made = try forkProcess(thread, ways[index], running: Child.self, &context)
                failAllocations(0)
            } catch {
                failAllocations(0)
                if error != .errno(.ENOMEM) { wrong(13) }
                if processTree.value.withLock(&context, { tree, _ in tree.count }) != processes { wrong(14) }
                if !isNothingLeft(before, &context) { wrong(15) }
            }
            _ = isOver(thread, &context)
        }
        log("    fork \(index): \(number - 1) allocations failed one by one")
        if made == 0 || number < 10 { wrong(16) }
        count(shared.value.forks)
        if waitFor(thread, made, &context).process != made { wrong(8) }
    }
}

private func becomeUser(
    _ user: UInt32, mostProcesses: UInt64, _ thread: borrowing ProgramThread, _ context: inout Sleepable
) {
    let credential = user == 0 ? Credential.root() : Credential(
        user: user, group: user, realUser: user, realGroup: user, savedUser: user, savedGroup: user,
        isInCapabilityMode: false)
    var new: Ref<Credential>? = Ref(credential)
    var limits: Ref<Limits>? = Ref(Limits { _ in Limits.Limit(current: mostProcesses, maximum: mostProcesses) })
    if new == nil || limits == nil { panic("no memory for a test") }
    thread.locked(&context) { state, _, _ in
        swap(&state.credential, &new!)
        let old = exchange(&state.limits, with: limits.take())
        limits = old
    }
    _ = consume new
    _ = consume limits
}

private func processCount(of user: UInt32, _ context: inout Sleepable) -> UInt64 {
    processTree.value.withLock(&context) { tree, _ in tree.processCount(of: user) }
}

private func setProcessLimit(_ limit: Int, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, _ in tree.processLimit = limit }
}

private func isRefused(_ thread: borrowing ProgramThread, _ context: inout Sleepable) -> Bool {
    do throws(Failure) {
        _ = try forkProcess(thread, .fork, running: Child.self, &context)
        count(shared.value.forks)
        return false
    } catch {
        count(shared.value.refusals)
        return error == .errno(.EAGAIN)
    }
}

/// `RLIMIT_NPROC` by the real user, and `kern.maxproc` with the places that are kept for the
/// privileged.
@inline(never) private func tryLimits(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    play(.hold)
    shared.value.letGo.store(false, ordering: .relaxed)
    becomeUser(1234, mostProcesses: 3, thread, &context)
    for _ in 0..<3 { if forkOnce(thread, .fork, &context) == 0 { wrong(17) } }
    let started = platform.value.now()
    if !isRefused(thread, &context) { wrong(18) }
    // Stock's half second.
    if platform.value.now() &- started < platform.value.frequency / 2 { wrong(19) }
    if processCount(of: 1234, &context) != 3 { wrong(20) }
    // The privileged have no limit of their own.
    becomeUser(0, mostProcesses: 1, thread, &context)
    let own = forkOnce(thread, .fork, &context)
    if own == 0 || processCount(of: 0, &context) == 0 { wrong(21) }

    let processes = processTree.value.withLock(&context) { tree, _ in tree.count }
    setProcessLimit(processes + 12, &context)
    becomeUser(1234, mostProcesses: 100, thread, &context)
    if forkOnce(thread, .fork, &context) == 0 { wrong(22) }
    if !isRefused(thread, &context) { wrong(23) }
    becomeUser(0, mostProcesses: 100, thread, &context)
    if forkOnce(thread, .fork, &context) == 0 { wrong(24) }
    setProcessLimit(ProcessTree.usualProcessLimit, &context)

    shared.value.letGo.store(true, ordering: .releasing)
    for _ in 0..<6 { if !waitOne(thread, .none, &context) { wrong(25) } }
    // Zombies counted until they were collected.
    if processCount(of: 1234, &context) != 0 || processCount(of: 0, &context) != 0 { wrong(26) }
}

private var mostOfGroup: Int { 24 }

/// A group of its own, which grows until a signal to the group ends it. True: it has ended.
@inline(never) private func fill(_ thread: borrowing ProgramThread, _ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        try setProcessGroup(by: thread.process, of: 0, to: 0, &context)
    } catch {
        wrong(27)
    }
    shared.value.ran.wrappingAdd(1, ordering: .releasing)
    var made = 0
    while !isOver(thread, &context) {
        if made < mostOfGroup && forkOnce(thread, random(4) == 0 ? .vfork : .fork, &context) != 0 {
            made += 1
        } else {
            pause(100, &context)
        }
    }
    return true
}

/// Forks while another thread of its process exits, or forks too.
@inline(never) private func forkAndForget(_ thread: borrowing ProgramThread, _ context: inout Sleepable) -> Bool {
    for _ in 0..<12 {
        if forkOnce(thread, random(3) == 0 ? .vfork : .fork, &context) == 0 { break }
        if random(2) == 0 { _ = waitOne(thread, .noHang, &context) }
        if isOver(thread, &context) { return true }
    }
    return false
}

// MARK: The test

/// The thread of `process`, on its list, and not running yet.
private func actor(
    _ number: Int32, _ act: Act, of process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Ref<Script> {
    let thread = try newProgramThread(number, of: process, &context)
    guard let script = Ref(Script(thread: thread, act: act)) else { throw .ENOMEM }
    return script
}

private func start(_ script: consuming Ref<Script>, _ context: inout Sleepable) throws(Errno) -> ThreadHandle {
    try spawn(Actor.self, script, "actor", priority: 120, &context)
}

private func newActorProcess(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    let process = try processes.process(nil, &context)
    catchSignals(SignalSet(.user1), in: process, &context)
    return process
}

/// Collects what has gone to process 1, until it has no child. One that stays is a failure.
@inline(never) private func reapOrphans(_ context: inout Sleepable) throws(Errno) {
    let initial = try initialProcess(&context)
    let any = WaitSelection(kind: WaitSelection.allKind, id: 0)
    let deadline = microseconds(10_000_000)
    while true {
        var report = ChildReport()
        var isFound = false
        do throws(Failure) {
            isFound = try waitForChild(of: initial, any, .exited | .noHang, &report, &context)
        } catch {
            if error != .errno(.ECHILD) { wrong(28) }
            return
        }
        if isFound {
            count(shared.value.collected)
            continue
        }
        if platform.value.now() > deadline { panic("a forked process does not end") }
        pause(100, &context)
    }
}

/// What the zones and frames have out, once what ended threads leave behind has gone: a
/// thread's stack and record go only after it, and a zombie is collected before its thread
/// has ended. A count taken earlier is too high, and what follows seems to have freed more.
private func settled(_ context: inout Sleepable) -> (frames: UInt64, items: UInt64) {
    var last = outstandingOfProcesses()
    var same = 0
    for _ in 0..<500 {
        sleepThread(until: microseconds(10_000), &context)
        finishDropped(&context)
        let now = outstandingOfProcesses()
        same = now.frames == last.frames && now.items == last.items && reapedThreads() >= endedThreads() ? same + 1 : 0
        last = now
        if same == 5 { break }
    }
    return last
}

/// One actor with a process of its own, start to end.
@inline(never) private func run(
    _ act: Act, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) {
    let process = try newActorProcess(processes, &context)
    try start(try actor(firstOfForkTest, act, of: process, &context), &context).join(&context)
    if endProcess(process, &context) != .exited(0) { wrong(29) }
    try reapOrphans(&context)
}

/// `SIGKILL` does not end the wait, which would leave the child on the parent's memory: it is
/// taken once the child has given it back.
@inline(never) private func killInVfork(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) {
    play(.hold, .vfork)
    shared.value.letGo.store(false, ordering: .relaxed)
    let process = try newActorProcess(processes, &context)
    let member = processReference(process, &context)
    let handle = try start(try actor(firstOfForkTest, .held, of: process, &context), &context)
    while !hasChild(process, &context) { pause(100, &context) }
    pause(2000, &context)
    sendSignal(.kill, to: member, &context)
    pause(5000, &context)
    if process.object.stage != .alive { wrong(30) }
    shared.value.letGo.store(true, ordering: .releasing)
    handle.join(&context)
    if endProcess(process, &context) != .killed(.kill, hasCore: false) { wrong(30) }
    try reapOrphans(&context)
}

/// Another thread's exit does end the wait, and the child keeps the memory.
@inline(never) private func exitInVfork(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) {
    play(.hold, .vfork)
    shared.value.letGo.store(false, ordering: .relaxed)
    let process = try newActorProcess(processes, &context)
    let one = try actor(firstOfForkTest, .held, of: process, &context)
    let two = try actor(firstOfForkTest + 1, .ender, of: process, &context)
    let first = try start(one, &context)
    let other = try start(two, &context)
    first.join(&context)
    other.join(&context)
    // The child still runs.
    if endProcess(process, &context) != .exited(7) { wrong(34) }
    shared.value.letGo.store(true, ordering: .releasing)
    try reapOrphans(&context)
}

/// `SIGKILL` to a group while its members fork: each child is made and killed, or not made.
@inline(never) private func killGroup(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) {
    let initial = try initialProcess(&context)
    let process = try newActorProcess(processes, &context)
    let group = process.object.id
    play(.hold)
    shared.value.letGo.store(false, ordering: .relaxed)
    let before = shared.value.ran.load(ordering: .relaxed)
    let handle = try start(try actor(firstOfForkTest, .group, of: process, &context), &context)
    while shared.value.ran.load(ordering: .acquiring) == before { pause(50, &context) }
    pause(random(3000), &context)
    // Some that are caught first, which fork restarts for.
    for _ in 0..<random(4) {
        do throws(Errno) { try sendSignal(Int32(Signal.user1.rawValue), to: -group, from: initial, &context) } catch { wrong(31) }
        pause(random(200), &context)
    }
    do throws(Errno) { try sendSignal(Int32(Signal.kill.rawValue), to: -group, from: initial, &context) } catch { wrong(31) }
    handle.join(&context)
    // Nobody is let go: what was not killed stays, and `reapOrphans` panics.
    if endProcess(process, &context) != .killed(.kill, hasCore: false) { wrong(32) }
    try reapOrphans(&context)
}

/// Two threads of one process: one forks, and the other forks too, or exits.
@inline(never) private func twoThreads(
    _ second: Act, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) {
    play(.leave)
    let process = try newActorProcess(processes, &context)
    // Both are on the list before one runs: a test's thread is not made by another.
    let one = try actor(firstOfForkTest, .forker, of: process, &context)
    let two = try actor(firstOfForkTest + 1, second, of: process, &context)
    let first = try start(one, &context)
    let other = try start(two, &context)
    first.join(&context)
    other.join(&context)
    let status = endProcess(process, &context)
    if second == .leaver && status != .exited(7) && status != .exited(0) { wrong(33) }
    try reapOrphans(&context)
}

@inline(never) private func forkRounds(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) {
    for _ in 0..<40 { try killGroup(processes, &context) }
    log("    \(shared.value.restarts.load(ordering: .relaxed)) restarts of fork")
    report("a signal to a group reaches what its members fork", shared.value.wrong.load(ordering: .relaxed) == 0)
    for _ in 0..<60 { try twoThreads(.leaver, processes, &context) }
    report("an exit against a fork by another thread", shared.value.wrong.load(ordering: .relaxed) == 0)
    for _ in 0..<20 { try twoThreads(.forker, processes, &context) }
    report("two threads of a process fork", shared.value.wrong.load(ordering: .relaxed) == 0)
    for _ in 0..<10 {
        play(.grow)
        shared.value.budget.store(150, ordering: .relaxed)
        try run(.grow, processes, &context)
    }
    report("a tree of processes grows and dies", shared.value.wrong.load(ordering: .relaxed) == 0)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testFork(_ context: inout Sleepable) {
    do throws(Errno) {
        try shared.start(Shared())
        shared.value.seed.store(platform.value.now() | 1, ordering: .relaxed)
        log("  seed \(shared.value.seed.load(ordering: .relaxed))")
        let processes = try TestProcesses(mountNumber: 96, &context)
        try run(.options, processes, &context)
        report("fork, vfork and rfork give a child what is asked for", shared.value.wrong.load(ordering: .relaxed) == 0)
        let isUserRight = try testUserFork(processes, &context)
        report("a program forks and vforks in user mode", isUserRight)
        // Once to fill what stays, such as the zones' first pages.
        try forkRounds(processes, &context)
        let before = settled(&context)
        let others = processTree.value.withLock(&context) { tree, _ in tree.count }
        try run(.vfork, processes, &context)
        report("vfork's parent waits for its child", shared.value.wrong.load(ordering: .relaxed) == 0)
        try killInVfork(processes, &context)
        report("no signal ends vfork's wait", shared.value.wrong.load(ordering: .relaxed) == 0)
        try exitInVfork(processes, &context)
        report("another thread's exit ends vfork's wait", shared.value.wrong.load(ordering: .relaxed) == 0)
        try run(.memory, processes, &context)
        report("fork without memory leaves nothing", shared.value.wrong.load(ordering: .relaxed) == 0)
        try run(.limits, processes, &context)
        report("fork keeps the limits on processes", shared.value.wrong.load(ordering: .relaxed) == 0)
        try forkRounds(processes, &context)
        finishDropped(&context)
        let left = processTree.value.withLock(&context) { tree, _ in tree.count }
        let exits = shared.value.exits.load(ordering: .relaxed)
        log("    \(shared.value.forks.load(ordering: .relaxed)) forks, \(exits) exits, \(shared.value.collected.load(ordering: .relaxed)) collected")
        report("forked processes leave nothing",
               left == others && isNothingLeft(before, &context) && shared.value.forks.load(ordering: .relaxed) > 500)
        let bits = shared.value.wrong.load(ordering: .relaxed)
        if bits != 0 { log("    wrong \(hex: bits)") }
        report("fork, exit and wait", bits == 0)
        processes.end(&context)
    } catch {
        panic("no memory for a test: error \(error.rawValue)")
    }
}
