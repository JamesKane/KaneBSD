// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Processes
import SignalFrame
import Signals
import Synchronization

// Threads that have a program's object, and end without returning (docs/lld/syscall-path.md,
// The program thread's record), and waits of such threads that posts end (Waiting, signals
// and restarts). Nothing runs in user mode here. The tests' `ProgramFormat` is set here.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private let begun = Atomic<UInt64>(0)
private let returned = Atomic<UInt64>(0)
private let exited = Atomic<UInt64>(0)
private let released = Atomic<UInt64>(0)
private let failures = Atomic<UInt64>(0)

private func check(_ isRight: Bool) {
    if !isRight { failures.wrappingAdd(1, ordering: .relaxed) }
}

/// What a waker gives, under a lock of the attender's own.
struct Mail: Waitable, ~Copyable {
    var hasToken = false
    let waiters = WaitList()
}

/// The numbers from here on are of the threads that are posted to.
private var firstAttender: Int32 { 1000 }
/// One that goes back to its wait at once, without a deadline.
private var closeAttender: Int32 { 1100 }
private var attenders: Int { 8 }
private var postRounds: Int { 400 }

/// What a test keeps of a thread that is posted to. `sent` is what has been sent to it,
/// `seen` how much of that it has taken, and `tokens` how many tokens it has got.
private struct Attendee: ~Copyable {
    let mail = SpinLock(Mail())
    let thread = Atomic<UInt64>(0)
    let sent = Atomic<UInt64>(0)
    let seen = Atomic<UInt64>(0)
    let tokens = Atomic<UInt64>(0)
}

private struct Attendees: ~Copyable {
    let all = InlineArray<9, Attendee> { _ in Attendee() }
}

private let attendees = Late<Attendees>()

private func slot(_ number: Int32) -> Int { number == closeAttender ? attenders : Int(number - firstAttender) }

// MARK: The format of the tests' programs

/// There is one kind of program in the kernel, so these answer for UserModeTest.swift's and
/// ThreadsTest.swift's threads too, by their numbers.
private func released(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    check(heldLocks().isEmpty)
    if isCallTest() { return callerReleased() }
    if thread.id >= firstOfForkTest { return forkReleased(thread, &context) }
    if thread.id >= firstStressed { return stressReleased(thread, &context) }
    if thread.id >= firstSignaled { return signaledReleased() }
    if thread.id >= firstCaller { return callerReleased() }
    if thread.id >= firstUser { return userReleased(Int(thread.id - firstUser)) }
    released.wrappingAdd(1, ordering: .relaxed)
}

private func delivered(_ thread: borrowing ProgramThread, _ taken: TakenSignal, _ context: inout Sleepable) {
    check(heldLocks().isEmpty)
    if isCallTest() { return calledDelivery(thread, taken, &context) }
    if thread.id >= firstOfForkTest { return forkDelivered() }
    if thread.id >= firstStressed { return stressDelivered(thread.id, taken, &context) }
    if thread.id >= firstSignaled { return deliverSignal(thread, taken, &context) }
    if thread.id >= firstCaller { return callerDelivered() }
    if thread.id >= firstUser { return userDelivered(Int(thread.id - firstUser)) }
    if thread.id < firstAttender { return check(false) }
    let at = slot(thread.id)
    check(taken.info.signal == .user1)
    attendees.value.all[at].seen.store(attendees.value.all[at].sent.load(ordering: .sequentiallyConsistent),
                                       ordering: .releasing)
}

private func trapped(_ thread: borrowing ProgramThread, _ trap: Trap, _ refusal: FaultRefusal?,
                     _ context: inout Sleepable) {
    if isCallTest() { return calledTrap(thread, trap, refusal, &context) }
    if thread.id >= firstOfForkTest { panic("a forked program of the test's has trapped") }
    if thread.id >= firstSignaled && thread.id < firstStressed {
        return programTrapSignal(thread, trap, refusal, &context)
    }
    if thread.id < firstUser || thread.id >= firstStressed { panic("a program that does not run has trapped") }
    if thread.id >= firstCaller { return callerTrapped(trap, &context) }
    userTrapped(Int(thread.id - firstUser), trap, refusal, &context)
}

// MARK: Threads that end

/// An even number finds nothing, goes on, and ends at its next return. An odd one finds a
/// signal that is pending, whose action says whether the call is made again.
private enum Runner: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        begun.wrappingAdd(1, ordering: .relaxed)
        let number = object.object.id
        check(!hasProgram())
        programs.value.give(object)
        check(hasProgram())
        check(programs.value.withCurrent { $0.id } == number)
        _ = programs.value.withCurrent { thread -> Void in answers(thread, &context) }
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }
}

@inline(never) private func answers(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
    let number = thread.id
    thread.startRunning(&context)
    let isOdd = number % 2 == 1
    if isOdd {
        thread.locked(&context) { state, name, spinning in
            do throws(Errno) {
                try state.queue(SignalInfo(number % 4 == 1 ? .user1 : .user2, .user), for: name, mustQueue: false)
            } catch {
                check(false)
            }
            state.lookAgain(name, &spinning)
        }
    } else {
        setOwnAttention(.signal)
    }
    let look = lookAtAttention(&context)
    check(look == (isOdd ? .interrupted(restart: number % 4 == 1) : .waitAgain))
    if !isOdd {
        check(returnToUser(&context) == .goOn)
        // The last thread of a process does not go by `thr_exit`.
        check(!thread.exitThread(&context))
    }
    thread.endProcess(.exited(number), &context)
    check(returnToUser(&context) == .neverAgain)
}

// MARK: Waits that posts end

/// Shared by all, and taken while they are posted to. Nothing ends a wait for it.
private let shared = Late<SleepLock<UInt64>>()

private let interruptions = Atomic<UInt64>(0)
private let timeouts = Atomic<UInt64>(0)

/// Waits, with every other thread without a deadline, until it is told to end. Without one,
/// a wake-up that is lost leaves it asleep, and the poster sees that.
private enum Attender: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        programs.value.give(object)
        _ = programs.value.withCurrent { program -> Void in
            program.startRunning(&context)
            // Releasing: the poster, which reads it acquiring, may post from then on.
            attendees.value.all[slot(program.id)].thread.store(
                KernelWorld().currentThread().rawValue, ordering: .releasing)
            attend(program.id, &context)
        }
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }
}

private func attend(_ number: Int32, _ context: inout Sleepable) {
    let at = slot(number)
    var turn = UInt64(number)
    while true {
        turn &+= 1
        let millisecond = platform.value.frequency / 1000
        let deadline: UInt64? = number % 2 == 0 ? nil : platform.value.now() &+ millisecond
        do throws(WaitEnd) {
            let _: Bool = try attendees.value.all[at].mail.wait(
                &context, reason: "attend", deadline: deadline, endsFor: .signals
            ) { mail, _ in
                if !mail.hasToken { return nil }
                mail.hasToken = false
                return true
            }
            attendees.value.all[at].tokens.wrappingAdd(1, ordering: .releasing)
        } catch {
            switch error {
            case .timedOut:
                check(deadline != nil && platform.value.now() >= deadline!)
                timeouts.wrappingAdd(1, ordering: .relaxed)
            case .interrupted(let restart):
                check(restart)
                if ownAttention().contains(.end) {
                    check(returnToUser(&context) == .neverAgain)
                    return
                }
                interruptions.wrappingAdd(1, ordering: .relaxed)
                if number == closeAttender {
                    // It takes nothing: its signal stays pending, so that a bit alone ends
                    // its wait each time. It clears the bit and only then looks at what is
                    // sent, and goes straight back.
                    clearOwnAttention(.signal)
                    attendees.value.all[at].seen.store(
                        attendees.value.all[at].sent.load(ordering: .sequentiallyConsistent), ordering: .releasing)
                } else {
                    // The way back takes the signal, and the hook sees it.
                    check(returnToUser(&context) == .goOn)
                }
            }
        }
        if number == closeAttender { continue }
        // So that posts find it computing, and waiting for a lock that sleeps.
        if turn % 3 == 0 {
            shared.value.withLock(&context) { count, context in
                count &+= 1
                if turn % 9 == 0 { sleepThread(until: platform.value.now() &+ millisecond / 10, &context) }
            }
        } else if turn % 3 == 1 {
            let until = platform.value.now() &+ millisecond / 20
            while platform.value.now() < until {}
        }
    }
}

/// False when a thread did not answer a post in 5 seconds.
private func answers(_ at: Int, sent: UInt64, tokens: UInt64, _ context: inout Sleepable) -> Bool {
    let deadline = platform.value.now() &+ 5 * platform.value.frequency
    while attendees.value.all[at].seen.load(ordering: .acquiring) < sent
            || attendees.value.all[at].tokens.load(ordering: .acquiring) < tokens {
        if platform.value.now() > deadline { return false }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
    }
    return true
}

/// A lock under which a bit alone is posted, and nothing is queued with it.
private let postLock = Late<SpinLock<Posted>>()
private struct Posted: ~Copyable {
    var count: UInt64 = 0
}

private func postBit(_ at: Int, _ context: inout Sleepable) {
    let thread = ThreadRef(attendees.value.all[at].thread.load(ordering: .relaxed))
    postLock.value.withLock(&context) { posted, spinning in
        posted.count &+= 1
        postAttention(.signal, to: thread, &spinning)
    }
}

private func clear(_ at: Int) {
    attendees.value.all[at].thread.store(0, ordering: .relaxed)
    attendees.value.all[at].sent.store(0, ordering: .relaxed)
    attendees.value.all[at].seen.store(0, ordering: .relaxed)
    attendees.value.all[at].tokens.store(0, ordering: .relaxed)
}

/// Starts an attender of `process`. The thread stays until it is joined, so it may be posted
/// to.
@inline(never) private func startAttender(
    _ number: Int32, _ name: ThreadName, of process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> ThreadHandle {
    clear(slot(number))
    let thread = try newProgramThread(number, of: process, &context)
    let handle = try spawn(Attender.self, thread, name, priority: 120, &context)
    while attendees.value.all[slot(number)].thread.load(ordering: .acquiring) == 0 {
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
    }
    return handle
}

/// Posts signals that count, signals that are ignored, and tokens, to threads that wait with
/// and without a deadline, and sees each that counts answered.
private func testAttention(_ processes: borrowing TestProcesses, _ seed: UInt64, _ context: inout Sleepable) -> Bool {
    var random = seed
    var sent = InlineArray<8, UInt64>(repeating: 0)
    var tokens = InlineArray<8, UInt64>(repeating: 0)
    var isRight = true
    do throws(Errno) {
        let process = try processes.process(nil, &context)
        catchSignals(SignalSet(.user1), in: process, &context)
        let member = processReference(process, &context)

        func start(_ index: Int, _ context: inout Sleepable) {
            if index == attenders { return post(&context) }
            do throws(Errno) {
                let handle = try startAttender(firstAttender + Int32(index), ThreadName("attender", index), of: process,
                                               &context)
                start(index + 1, &context)
                handle.join(&context)
            } catch {
                panic("spawn: error \(error.rawValue)")
            }
        }

        func post(_ context: inout Sleepable) {
            for round in 0..<postRounds {
                // Quiet now and then, so that deadlines come.
                if round % 16 == 0 {
                    sleepThread(until: platform.value.now() &+ platform.value.frequency / 300, &context)
                }
                for index in 0..<attenders {
                    random = random &* 6_364_136_223_846_793_005 &+ 1
                    switch (random >> 33) % 4 {
                    case 0, 1:
                        sent[index] += 1
                        attendees.value.all[index].sent.store(sent[index], ordering: .sequentiallyConsistent)
                        sendSignal(.user1, to: member, thread: firstAttender + Int32(index), &context)
                    case 2:
                        // Nothing is pending for it: the wait goes on.
                        postBit(index, &context)
                    default:
                        // One at a time, so that each is counted.
                        if !answers(index, sent: 0, tokens: tokens[index], &context) { isRight = false }
                        tokens[index] += 1
                        attendees.value.all[index].mail.withLock(&context) { mail, spinning in
                            mail.hasToken = true
                            mail.waiters.wakeOne(&spinning)
                        }
                    }
                }
                for index in 0..<attenders where !answers(index, sent: sent[index], tokens: tokens[index], &context) {
                    log("    attender \(index): not answered, \(sent[index]) sent and \(tokens[index]) tokens")
                    isRight = false
                }
                if !isRight { break }
            }
            // Also one that sleeps on for want of a wake-up.
            for index in 0..<attenders {
                askToEnd(firstAttender + Int32(index), of: process, &context)
            }
        }

        start(0, &context)
        endProcess(process, &context)
    } catch {
        panic("no memory for a test: error \(error.rawValue)")
    }
    return isRight
}

/// Without arm64's `fenceAfterOrderedStore`, one of the first 5,000 was lost each time.
private var closePosts: UInt64 { 20_000 }

/// Posts to a thread just as it goes back to its wait: either the poster sees the wait, or the
/// thread sees the post. The pause between its answer and the next post grows from nothing to
/// longer than its way there, over and over.
@inline(never) private func testClosePosts(_ processes: borrowing TestProcesses, _ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        let process = try processes.process(nil, &context)
        catchSignals(SignalSet(.user1), in: process, &context)
        let handle = try startAttender(closeAttender, "close attender", of: process, &context)
        let at = slot(closeAttender)
        // Pending for good, with nobody told: a post is then the bit alone, and waits for no
        // lock that the thread has on its way.
        process.object.state.withLock(&context) { state, _ in
            do throws(Errno) {
                guard let name = state.threadNumbered(closeAttender) else { panic("the attender is gone") }
                try state.queue(SignalInfo(.user1, .user), for: name, mustQueue: false)
            } catch {
                panic("a signal is refused")
            }
        }
        var number: UInt64 = 0
        var isRight = true
        while isRight && number < closePosts {
            number += 1
            attendees.value.all[at].sent.store(number, ordering: .sequentiallyConsistent)
            postBit(at, &context)
            let deadline = platform.value.now() &+ 2 * platform.value.frequency
            while attendees.value.all[at].seen.load(ordering: .acquiring) < number {
                if platform.value.now() > deadline {
                    log("    post \(number) was not answered")
                    isRight = false
                    break
                }
            }
            for _ in 0..<number % 1024 { _ = attendees.value.all[at].thread.load(ordering: .relaxed) }
        }
        askToEnd(closeAttender, of: process, &context)
        handle.join(&context)
        endProcess(process, &context)
        return isRight
    } catch {
        panic("no memory for a test: error \(error.rawValue)")
    }
}

private func testAttentions(
    _ processes: borrowing TestProcesses, _ loader: borrowing LoaderMetadata, _ context: inout Sleepable
) {
    do throws(Errno) {
        try shared.start(SleepLock(0))
        try postLock.start(SpinLock(Posted()))
        try attendees.start(Attendees())
    } catch {
        panic("no locks: error \(error.rawValue)")
    }
    let setting = loader.number(of: "debug.kane.preempt_seed") ?? 0
    setPreemptSeed(0)
    report("posts to threads that wait", testAttention(processes, 1, &context))
    report("posts to a thread that goes to its wait", testClosePosts(processes, &context))
    let seed = setting != 0 ? setting : platform.value.now() | 1
    log("  with random preemption, seed \(seed)")
    setPreemptSeed(seed)
    report("posts to threads that wait", testAttention(processes, seed, &context))
    setPreemptSeed(setting)
    log("    \(interruptions.load(ordering: .relaxed)) interruptions, \(timeouts.load(ordering: .relaxed)) time-outs")
    report("waits were interrupted and timed out",
           interruptions.load(ordering: .relaxed) > 0 && timeouts.load(ordering: .relaxed) > 0
               && failures.load(ordering: .relaxed) == 0)
}

private var runners: Int32 { 100 }

@inline(never) private func runEach(_ processes: borrowing TestProcesses, _ context: inout Sleepable) throws(Errno) {
    for number in 0..<runners {
        let process = try processes.process(nil, &context)
        catchSignals(SignalSet(.user1), in: process, &context)
        catchSignals(SignalSet(.user2), .none, in: process, &context)
        let thread = try newProgramThread(number, of: process, &context)
        // Joined, so the thread's end is seen though `run` has not returned.
        try spawn(Runner.self, thread, ThreadName("program", Int(number)), priority: 120, &context).join(&context)
        returned.wrappingAdd(1, ordering: .relaxed)
        check(process.object.state.withLock(&context) { state, _ in state.threads.count } == 0)
        // Its exit was the thread's, with the thread's number.
        if endProcess(process, &context) == .exited(number) { exited.wrappingAdd(1, ordering: .relaxed) }
    }
    while reapedThreads() < endedThreads() { sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context) }
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testPrograms(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    do throws(Errno) {
        try startPrograms()
        try setProgramFormat(of: .test, ProgramFormat(
            systemCall: userSystemCall, trapped: trapped, deliver: delivered, released: released))
    } catch {
        panic("no programs: error \(error.rawValue)")
    }
    var isRefused = false
    do throws(Errno) { _ = try Programs<ProgramThread>() } catch { isRefused = error == .EBUSY }
    report("there is one kind of program", isRefused)
    // This thread has none.
    check(!hasProgram() && programs.value.withCurrent { $0.id } == nil)

    do throws(Errno) {
        let processes = try TestProcesses(mountNumber: 92, &context)
        // Once to fill what stays, such as the zones' first pages.
        try runEach(processes, &context)
        let before = settled(&context)
        begun.store(0, ordering: .relaxed)
        returned.store(0, ordering: .relaxed)
        exited.store(0, ordering: .relaxed)
        released.store(0, ordering: .relaxed)
        try runEach(processes, &context)
        let count = UInt64(runners)
        report("threads that end without returning",
               begun.load(ordering: .relaxed) == count && returned.load(ordering: .relaxed) == count
                   && exited.load(ordering: .relaxed) == count && released.load(ordering: .relaxed) == count
                   && isNothingLeft(before, &context) && failures.load(ordering: .relaxed) == 0)
        testAttentions(processes, loader, &context)
        processes.end(&context)
    } catch {
        panic("no memory for a test: error \(error.rawValue)")
    }
}
