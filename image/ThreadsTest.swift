// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Processes
import Signals
import Synchronization

// The threads of programs (docs/lld/process-lifecycle.md, Gathering the threads), with real
// threads that stand for programs: they gather each other at the boundary and to end, are
// stopped, continued and killed, make new threads and end. Each thread looks at its
// `attention` as the way back does. The races have their models in check/Models.
//
// Whatever does not get out of the way ends the boot with a panic that says where the
// threads are.

/// The numbers from here on are of the threads of this test.
var firstStressed: Int32 { 5000 }

private var slots: Int { 64 }
private var mostThreads: Int { 7 }
private var rounds: Int { 60 }

private struct Slot: ~Copyable {
    /// It is past its way back, so it may touch what is the process's.
    let isAtWork = Atomic<Bool>(false)
    /// What it does, for the panic's message.
    let doing = Atomic<UInt64>(0)
}

private struct Stress: ~Copyable {
    let slots = InlineArray<64, Slot> { _ in Slot() }
    let parker = SpinLock(Mail())
    let nextNumber = Atomic<Int32>(5000)
    let seed = Atomic<UInt64>(1)
    /// A gatherer at the boundary has found the others out of the way.
    let isThrough = Atomic<Bool>(false)
    /// How many have come to gather.
    let arrivals = Atomic<UInt64>(0)
    /// The wait of `vfork`'s parent is over up to this turn.
    let releases = Atomic<UInt64>(0)
    let delivered = Atomic<UInt64>(0)
    let exits = Atomic<UInt64>(0)
    let wrong = Atomic<UInt64>(0)
    // What has happened, so that a run which did none of one of these says nothing.
    let forks = Atomic<UInt64>(0)
    let executions = Atomic<UInt64>(0)
    let refused = Atomic<UInt64>(0)
    let borrows = Atomic<UInt64>(0)
    let made = Atomic<UInt64>(0)
    let left = Atomic<UInt64>(0)
    let stopsTold = Atomic<UInt64>(0)
    let kills = Atomic<UInt64>(0)
}

private let stress = Late<Stress>()

private func wrong(_ bit: UInt64) { stress.value.wrong.bitwiseOr(1 << bit, ordering: .relaxed) }

private func count(_ counter: borrowing Atomic<UInt64>) { counter.wrappingAdd(1, ordering: .relaxed) }

private func random(_ limit: UInt64) -> UInt64 {
    var value = stress.value.seed.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).newValue
    value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
    value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
    return (value ^ value >> 31) % limit
}

private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.now() &+ platform.value.frequency / 1000 * count }

private func slot(_ number: Int32) -> Int { Int(number) % slots }

// MARK: The format

func stressReleased(_ number: Int32, _ context: inout Sleepable) {
    stress.value.slots[slot(number)].isAtWork.store(false, ordering: .sequentiallyConsistent)
}

func stressDelivered(_ number: Int32, _ taken: TakenSignal, _ context: inout Sleepable) {
    // It would write its stack while the gatherer copies the memory.
    if stress.value.isThrough.load(ordering: .sequentiallyConsistent) { wrong(0) }
    if taken.info.signal != .user1 && taken.info.signal != .user2 { wrong(1) }
    count(stress.value.delivered)
}

func stressExits(_ thread: borrowing ProgramThread, _ status: ExitStatus, _ context: inout Sleepable) {
    let isAlone = thread.locked(&context) { state, name, _ in
        state.isAlone(name) && state.gathering?.kind == .end && !state.isStopped
    }
    if !isAlone { wrong(2) }
    exitStage(thread.process, &context)
    count(stress.value.exits)
}

// MARK: A thread of a program

private enum Worker: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        programs.value.give(object)
        _ = programs.value.withCurrent { thread -> Void in
            thread.startRunning(&context)
            work(thread, &context)
        }
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }
}

/// Ways back and calls, until a way back says that the thread has ended all it had.
private func work(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let at = slot(thread.id)
    while true {
        stress.value.slots[at].isAtWork.store(false, ordering: .sequentiallyConsistent)
        stress.value.slots[at].doing.store(1, ordering: .relaxed)
        while ownAttention() != .none {
            if returnToUser(&context) == .neverAgain { return }
        }
        stress.value.slots[at].isAtWork.store(true, ordering: .sequentiallyConsistent)
        call(thread, at, &context)
    }
}

/// One call of a program, or a moment in it.
@inline(never) private func call(_ thread: borrowing ProgramThread, _ at: Int, _ context: inout Sleepable) {
    let what = random(100)
    stress.value.slots[at].doing.store(100 + what, ordering: .relaxed)
    switch what {
    case 0..<30: sleep(&context)
    case 30..<50:
        let until = platform.value.now() &+ platform.value.frequency / 20_000
        while platform.value.now() < until {}
    case 50..<64: gather(thread, at, isExecution: false, &context)
    case 64..<69: gather(thread, at, isExecution: true, &context)
    case 69..<76: borrow(thread, at, &context)
    case 76..<85: newThread(thread, &context)
    case 85..<92: if thread.exitThread(&context) { count(stress.value.left) }
    case 92..<97: changeMask(thread, &context)
    case 97: if random(12) == 0 { thread.endProcess(.exited(7), &context) }
    case 98: signalItself(thread, &context)
    default: break
    }
}

/// `kill` of its own process, with a signal that no thread blocks: this thread is the one that
/// is asked, whichever others there are. Only it clears its bit.
@inline(never) private func signalItself(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let isStopped = processTree.value.withLock(&context) { tree, spinning in
        let member = ProcessRef(thread.process, &tree)
        tree.send(SignalInfo(.user1, .user), to: member, &spinning)
        return thread.process.object.state.withLock(&spinning) { state, _ in state.isStopped }
    }
    let asked = ownAttention()
    if !isStopped && !asked.contains(.signal) && !asked.contains(.end) { wrong(9) }
}

/// A call that waits for something, which signals end.
@inline(never) private func sleep(_ context: inout Sleepable) {
    do throws(WaitEnd) {
        let _: Bool = try stress.value.parker.wait(
            &context, reason: "call", deadline: milliseconds(1 + random(3)), endsFor: .signals
        ) { _, _ in nil }
    } catch {}
}

/// `fork`, or `execve` with its commit.
@inline(never) private func gather(
    _ thread: borrowing ProgramThread, _ at: Int, isExecution: Bool, _ context: inout Sleepable
) {
    waitForASecond()
    if !thread.gatherAtBoundary(&context) { return count(stress.value.refused) }
    stress.value.isThrough.store(true, ordering: .sequentiallyConsistent)
    othersAreOut(thread, &context)
    // A part of the call that sleeps, as a read of the file does.
    if random(2) == 0 { sleep(&context) }
    othersAreOut(thread, &context)
    stress.value.isThrough.store(false, ordering: .sequentiallyConsistent)
    if isExecution {
        thread.endOthers(&context)
        let count = thread.locked(&context) { state, _, _ in state.threads.count }
        if count != 1 { wrong(3) }
        for other in 0..<slots where other != at && stress.value.slots[other].isAtWork.load(ordering: .sequentiallyConsistent) {
            wrong(4)
        }
        stress.value.executions.wrappingAdd(1, ordering: .relaxed)
    } else {
        thread.endGathering(&context)
        stress.value.forks.wrappingAdd(1, ordering: .relaxed)
    }
}

/// Waits a moment for another that comes to gather, so that two often do so at once: by
/// chance alone that happens a few times in a run, and in some runs never.
private func waitForASecond() {
    let mine = stress.value.arrivals.wrappingAdd(1, ordering: .relaxed).newValue
    let until = platform.value.now() &+ platform.value.frequency / 5_000
    while stress.value.arrivals.load(ordering: .relaxed) == mine && platform.value.now() < until {}
}

/// Under the process's lock: each other thread of it is parked, and none is at work.
@inline(never) private func othersAreOut(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let isRight = thread.locked(&context) { state, name, _ in state.areParked(othersThan: name) }
    if !isRight { wrong(5) }
    // Those that are on the list, by their numbers.
    for other in 0..<slots where other != slot(thread.id) {
        if stress.value.slots[other].isAtWork.load(ordering: .sequentiallyConsistent) { wrong(6) }
    }
}

/// The wait of `vfork`'s parent: parked, until the child gives the memory back.
@inline(never) private func borrow(_ thread: borrowing ProgramThread, _ at: Int, _ context: inout Sleepable) {
    let turn = stress.value.releases.load(ordering: .relaxed)
    // Before it is parked: from then on a gatherer may look.
    stress.value.slots[at].isAtWork.store(false, ordering: .sequentiallyConsistent)
    thread.park(&context)
    do throws(WaitEnd) {
        try thread.process.object.state.wait(
            on: thread.process.object.released, &context, reason: "vfork", deadline: nil, endsFor: .end
        ) { _, _ -> Void? in stress.value.releases.load(ordering: .relaxed) != turn ? () : nil }
    } catch {
        // Its end: it goes to the way back, still parked.
        return
    }
    if thread.unpark(&context) {
        stress.value.slots[at].isAtWork.store(true, ordering: .sequentiallyConsistent)
        count(stress.value.borrows)
    }
}

private func release(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    process.object.state.withLock(&context) { state, spinning in
        stress.value.releases.wrappingAdd(1, ordering: .relaxed)
        process.object.released.wakeAll(&state, &spinning)
    }
}

/// `thr_new`, as far as threads go. False when there are as many as there may be.
@discardableResult
@inline(never) private func addThread(
    _ process: borrowing Ref<Process>, mask: SignalSet, _ context: inout Sleepable
) -> Bool {
    let has = process.object.state.withLock(&context) { state, _ in state.threads.count }
    if has >= mostThreads { return false }
    start(listThread(process, mask: mask, &context), &context)
    return true
}

/// On the list, and not running yet.
private func listThread(
    _ process: borrowing Ref<Process>, mask: SignalSet, _ context: inout Sleepable
) -> Ref<ProgramThread> {
    let number = stress.value.nextNumber.wrappingAdd(1, ordering: .relaxed).oldValue
    stress.value.slots[slot(number)].doing.store(0, ordering: .relaxed)
    do throws(Errno) {
        return try newProgramThread(number, of: process, mask: mask, &context)
    } catch {
        panic("no thread for a test: error \(error.rawValue)")
    }
}

private func start(_ thread: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
    let name = ThreadName("thread", slot(thread.object.id))
    do throws(Errno) {
        // It goes on alone: the list and its program's object keep what it needs.
        _ = try spawn(Worker.self, thread, name, priority: 120, &context)
    } catch {
        panic("no thread for a test: error \(error.rawValue)")
    }
}

private func newThread(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let process = thread.process.share()
    if addThread(process, mask: .none, &context) { count(stress.value.made) }
}

/// Blocks or unblocks `SIGUSR2`. `SIGUSR1` no thread blocks, so each one that is sent to the
/// process has to be taken.
@inline(never) private func changeMask(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let mask: SignalSet = random(2) == 0 ? SignalSet(.user2) : .none
    thread.locked(&context) { state, name, spinning in state.changeMask(of: name, to: mask, &spinning) }
}

// MARK: Who stops, continues and kills them

/// Where each thread of the process is, and no more boot.
private func fail(_ why: StaticString, _ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    log("    \(why)")
    process.object.state.withLock(&context) { state, _ in
        log("    stopped \(state.isStopped ? 1 : 0), gathering \(state.gathering == nil ? 0 : state.gathering?.kind == .end ? 2 : 1), \(state.threads.count) threads")
        var at = state.firstThread()
        while let name = at {
            let its = state.standing(of: name)
            log("    thread \(its.number): parked \(its.isParked ? 1 : 0), stopped \(its.isStopped ? 1 : 0), ending \(its.isEnding ? 1 : 0), doing \(stress.value.slots[slot(its.number)].doing.load(ordering: .relaxed))")
            at = state.thread(after: name)
        }
    }
    panic("a thread of a program does not get out of the way")
}

/// Whether the process is on its way out, so that stops and signals may come to nothing. The
/// commit of `execve` ends threads too, but the process stays, and takes them after it.
private func isEnding(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    let stage = process.object.stage
    return stage != .alive || process.object.state.withLock(&context) { state, _ in
        state.isExiting && state.stopped == nil || state.threads.count == 0
    }
}

extension ProcessState {
    /// Who gathers for the end has the note of an exit.
    fileprivate var isExiting: Bool {
        mutating get {
            guard let gathering, gathering.kind == .end else { return false }
            var at = firstThread()
            while let name = at {
                if standing(of: name).serial == gathering.gatherer { return noteKind(of: name) == .process }
                at = thread(after: name)
            }
            return false
        }
    }
}

/// Waits until `body` is true. Ten seconds without it are a failure. The waiting of
/// `vfork`'s parents is ended all the while, as their children would.
private func until(
    _ why: StaticString, _ process: borrowing Ref<Process>, _ context: inout Sleepable,
    _ body: (inout Sleepable) -> Bool
) {
    let deadline = milliseconds(10_000)
    var turns = 0
    while !body(&context) {
        if platform.value.now() > deadline { fail(why, process, &context) }
        turns += 1
        if turns % 8 == 0 { release(process, &context) }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 10_000, &context)
    }
}

/// `SIGSTOP`, the parent hears of it, a signal while it is stopped, `SIGCONT`, and the signal
/// is taken.
@inline(never) private func stopAndContinue(
    _ process: borrowing Ref<Process>, _ parent: borrowing Ref<Process>, _ member: ProcessRef,
    _ context: inout Sleepable
) {
    // What it was told before.
    parent.object.state.withLock(&context) { state, _ in state.throwAway(.all, of: nil) }
    sendSignal(.stop, to: member, &context)
    var isTold = false
    until("a stop is not told", process, &context) { context in
        isTold = process.object.state.withLock(&context) { state, _ in state.stopped?.isParentTold == true }
        return isTold || isEnding(process, &context)
    }
    if !isTold { return }
    // The stop is marked as told before its record is written, both under the tree's lock.
    let told = processTree.value.withLock(&context) { _, spinning in
        parent.object.state.withLock(&spinning) { state, _ in state.dequeue(.child, of: nil) }
    }
    // A kill or an exit may have ended the stop since, and rewritten nothing.
    if told?.code != .stopped { wrong(7) }
    count(stress.value.stopsTold)
    let before = stress.value.delivered.load(ordering: .relaxed)
    sendSignal(.user1, to: member, &context)
    if random(2) == 0 { sleepThread(until: milliseconds(random(3)), &context) }
    sendSignal(.resume, to: member, &context)
    until("a signal sent while stopped is not taken", process, &context) { context in
        stress.value.delivered.load(ordering: .relaxed) != before || isEnding(process, &context)
    }
}

@inline(never) private func round(
    _ processes: borrowing TestProcesses, _ parent: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) {
    let parentRef = processReference(parent, &context)
    let process = try processes.process(601, parentRef, &context)
    catchSignals(SignalSet(.user1), in: process, &context)
    catchSignals(SignalSet(.user2), .none, in: process, &context)
    let member = processReference(process, &context)
    let exits = stress.value.exits.load(ordering: .relaxed)
    // All are on the list before one runs. In a program only its own threads make others, so
    // none comes while the rest are gathered.
    let first = listThread(process, mask: .none, &context), second = listThread(process, mask: .none, &context)
    let third = listThread(process, mask: .none, &context), fourth = listThread(process, mask: .none, &context)
    start(first, &context)
    start(second, &context)
    start(third, &context)
    start(fourth, &context)
    let steps = 4 + random(40)
    for _ in 0..<steps {
        if isEnding(process, &context) { break }
        switch random(10) {
        case 0, 1: stopAndContinue(process, parent, member, &context)
        case 2: sendSignal(.user1, to: member, &context)
        case 3: sendSignal(.user2, to: member, &context)
        case 4: release(process, &context)
        case 5:
            // Stopped and not continued for a while, with whatever the threads do then.
            sendSignal(.stop, to: member, &context)
            sleepThread(until: milliseconds(random(3)), &context)
            sendSignal(.resume, to: member, &context)
        default: sleepThread(until: platform.value.now() &+ platform.value.frequency / 4_000, &context)
        }
    }
    // Stopped or not, `SIGKILL` ends it.
    if random(2) == 0 { sendSignal(.stop, to: member, &context) }
    if !isEnding(process, &context) { count(stress.value.kills) }
    sendSignal(.kill, to: member, &context)
    until("a killed process stays", process, &context) { context in
        process.object.state.withLock(&context) { state, _ in state.threads.count == 0 }
    }
    if stress.value.exits.load(ordering: .relaxed) != exits + 1 { wrong(8) }
    // Before the tree lets go of a child, its record leaves its parent's queue.
    processTree.value.withLock(&context) { tree, spinning in tree.withdrawChildSignal(member, &spinning) }
    while reapedThreads() < endedThreads() { sleepThread(until: milliseconds(1), &context) }
    endProcess(process, &context)
}

@inline(never) private func stressRounds(
    _ processes: borrowing TestProcesses, _ count: Int, _ context: inout Sleepable
) throws(Errno) {
    let parent = try processes.process(600, nil, &context)
    catchSignals(SignalSet(.child), in: parent, &context)
    for _ in 0..<count { try round(processes, parent, &context) }
    endProcess(parent, &context)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testThreadsOfPrograms(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    let setting = loader.number(of: "debug.kane.preempt_seed") ?? 0
    let seed = setting != 0 ? setting : platform.value.now() | 1
    log("  threads of programs, seed \(seed)")
    do throws(Errno) {
        try stress.start(Stress())
        stress.value.seed.store(seed, ordering: .relaxed)
        setPreemptSeed(seed)
        let processes = try TestProcesses(mountNumber: 94, &context)
        // Once to fill what stays, such as the zones' first pages and stacks.
        try stressRounds(processes, 4, &context)
        finishDropped(&context)
        let before = outstandingOfProcesses()
        try stressRounds(processes, rounds, &context)
        let isEmpty = isNothingLeft(before, &context)
        setPreemptSeed(setting)
        let bits = stress.value.wrong.load(ordering: .relaxed)
        let counts: InlineArray<8, UInt64> = [
            stress.value.forks.load(ordering: .relaxed), stress.value.executions.load(ordering: .relaxed),
            stress.value.refused.load(ordering: .relaxed), stress.value.borrows.load(ordering: .relaxed),
            stress.value.made.load(ordering: .relaxed), stress.value.left.load(ordering: .relaxed),
            stress.value.stopsTold.load(ordering: .relaxed), stress.value.kills.load(ordering: .relaxed),
        ]
        log("    \(counts[0]) forks, \(counts[1]) executions, \(counts[2]) second gatherers, \(counts[3]) vforks")
        log("    \(counts[4]) new threads, \(counts[5]) ended themselves, \(counts[6]) stops told, \(counts[7]) kills")
        var isAll = true
        for index in 0..<8 where counts[index] == 0 { isAll = false }
        if bits != 0 { log("    wrong \(hex: bits)") }
        if !isAll { log("    one of these has not happened") }
        report("threads are gathered, stopped and ended", bits == 0 && isAll)
        report("nothing is left of threads", isEmpty)
        processes.end(&context)
    } catch {
        log("    error \(error.rawValue)")
        report("threads of programs", false)
    }
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
