// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Synchronization

// Threads that have a program's object, and end without returning (docs/lld/syscall-path.md,
// The program thread's record), and waits of such threads that posts end (Waiting, signals
// and restarts). Nothing runs in user mode here.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private let begun = Atomic<UInt64>(0)
private let returned = Atomic<UInt64>(0)
private let freed = Atomic<UInt64>(0)
private let failures = Atomic<UInt64>(0)

private func check(_ isRight: Bool) {
    if !isRight { failures.wrappingAdd(1, ordering: .relaxed) }
}

/// What a waker gives, under a lock of the object's own.
struct Mail: Waitable, ~Copyable {
    var hasToken = false
    let waiters = WaitList()
}

/// The numbers from here on are of the threads that are posted to.
private var firstAttender: UInt64 { 1000 }

/// It stands for `services/process`'s until that is built. Numbers from `firstUser` on are of
/// the threads that run in user mode, which UserModeTest.swift answers for: there is one kind
/// of program in the kernel.
struct TestProgram: ~Copyable, ProgramObject {
    let references = RefCount()
    let number: UInt64
    // For those that are posted to. `sent` is what is pending, `seen` what the thread has
    // taken of it, and `tokens` how many tokens it has got.
    let mail = SpinLock(Mail())
    let thread = Atomic<UInt64>(0)
    let sent = Atomic<UInt64>(0)
    let seen = Atomic<UInt64>(0)
    let tokens = Atomic<UInt64>(0)
    init(_ number: UInt64) { self.number = number }
    deinit { freed.wrappingAdd(1, ordering: .relaxed) }

    static func lookAtAttention(_ object: borrowing TestProgram, _ context: inout Sleepable) -> Look {
        if object.number >= firstAttender {
            check(heldLocks().isEmpty)
            // Before the look, so that a later poster sets it again.
            clearOwnAttention(.signal)
            if ownAttention().contains(.end) { return .interrupted(restart: false) }
            let isNew = object.sent.load(ordering: .sequentiallyConsistent) != object.seen.load(ordering: .relaxed)
            return isNew ? .interrupted(restart: true) : .waitAgain
        }
        sleepThread(until: platform.value.now(), &context)
        return object.number % 2 == 0 ? .waitAgain : .interrupted(restart: object.number % 4 == 1)
    }
    static func returnToUser(_ object: borrowing TestProgram, _ context: inout Sleepable) -> Boundary {
        if object.number >= firstUser { return userBoundary(Int(object.number - firstUser), &context) }
        return object.number % 2 == 0 ? .goOn : .neverAgain
    }
    static func trapped(_ object: borrowing TestProgram, _ trap: Trap, _ refusal: FaultRefusal?,
                        _ context: inout Sleepable) {
        if object.number < firstUser { panic("a program that does not run has trapped") }
        userTrapped(Int(object.number - firstUser), trap, refusal, &context)
    }
}

let programs = Late<Programs<TestProgram>>()

private enum Runner: ThreadBody {
    static func run(_ object: consuming Ref<TestProgram>, _ context: inout Sleepable) {
        begun.wrappingAdd(1, ordering: .relaxed)
        let number = object.object.number
        check(!hasProgram())
        programs.value.give(object)
        check(hasProgram())
        check(programs.value.withCurrent { $0.number } == number)
        let look = lookAtAttention(&context)
        check(look == (number % 2 == 0 ? .waitAgain : .interrupted(restart: number % 4 == 1)))
        check(returnToUser(&context) == (number % 2 == 0 ? .goOn : .neverAgain))
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }
}

// MARK: Waits that posts end

/// One that goes back to its wait at once, without a deadline.
private var closeAttender: UInt64 { 1100 }
private var attenders: Int { 8 }
private var postRounds: Int { 400 }

/// Shared by all, and taken while they are posted to. Nothing ends a wait for it.
private let shared = Late<SleepLock<UInt64>>()

private let interruptions = Atomic<UInt64>(0)
private let timeouts = Atomic<UInt64>(0)

/// Waits, with every other thread without a deadline, until it is told to end. Without one,
/// a wake-up that is lost leaves it asleep, and the poster sees that.
private enum Attender: ThreadBody {
    static func run(_ object: consuming Ref<TestProgram>, _ context: inout Sleepable) {
        programs.value.give(object)
        _ = programs.value.withCurrent { program -> Void in
            // Releasing: the poster, which reads it acquiring, may post from then on.
            program.thread.store(KernelWorld().currentThread().rawValue, ordering: .releasing)
            attend(program, &context)
        }
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }
}

private func attend(_ program: borrowing TestProgram, _ context: inout Sleepable) {
    var turn: UInt64 = program.number
    while true {
        turn &+= 1
        let millisecond = platform.value.frequency / 1000
        let deadline: UInt64? = program.number % 2 == 0 ? nil : platform.value.now() &+ millisecond
        do throws(WaitEnd) {
            let _: Bool = try program.mail.wait(&context, reason: "attend", deadline: deadline, endsFor: .signals) {
                mail, _ in
                if !mail.hasToken { return nil }
                mail.hasToken = false
                return true
            }
            program.tokens.wrappingAdd(1, ordering: .releasing)
        } catch {
            switch error {
            case .timedOut:
                check(deadline != nil && platform.value.now() >= deadline!)
                timeouts.wrappingAdd(1, ordering: .relaxed)
            case .interrupted(let restart):
                if !restart { return }
                interruptions.wrappingAdd(1, ordering: .relaxed)
                program.seen.store(program.sent.load(ordering: .sequentiallyConsistent), ordering: .releasing)
            }
        }
        if program.number == closeAttender { continue }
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
private func answers(_ object: borrowing Ref<TestProgram>, sent: UInt64, tokens: UInt64,
                     _ context: inout Sleepable) -> Bool {
    let deadline = platform.value.now() &+ 5 * platform.value.frequency
    while object.object.seen.load(ordering: .acquiring) < sent || object.object.tokens.load(ordering: .acquiring) < tokens {
        if platform.value.now() > deadline { return false }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
    }
    return true
}

/// The stand-in for the process's lock, under which a thread is posted to.
private let processLock = Late<SpinLock<Posted>>()
private struct Posted: ~Copyable {
    var count: UInt64 = 0
}

private func postLocked(_ bits: Attention, to object: borrowing Ref<TestProgram>, _ context: inout Sleepable) {
    let thread = ThreadRef(object.object.thread.load(ordering: .relaxed))
    processLock.value.withLock(&context) { posted, spinning in
        posted.count &+= 1
        postAttention(bits, to: thread, &spinning)
    }
}

/// Posts signals that count, signals that are ignored, and tokens, to threads that wait with
/// and without a deadline, and sees each that counts answered.
private func testAttention(_ seed: UInt64, _ context: inout Sleepable) -> Bool {
    let objects = InlineArray<8, Ref<TestProgram>> { index in
        guard let object = Ref(TestProgram(firstAttender + UInt64(index))) else { panic("no memory for a test") }
        return object
    }
    var sent = InlineArray<8, UInt64>(repeating: 0)
    var tokens = InlineArray<8, UInt64>(repeating: 0)
    var random = seed
    var isRight = true

    func start(_ index: Int, _ context: inout Sleepable) {
        if index == attenders { return post(&context) }
        do throws(Errno) {
            // The thread stays until it is joined, so it may be posted to.
            let handle = try spawn(Attender.self, objects[index].share(), ThreadName("attender", index), priority: 120,
                                   &context)
            while objects[index].object.thread.load(ordering: .acquiring) == 0 {
                sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
            }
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
                    objects[index].object.sent.store(sent[index], ordering: .sequentiallyConsistent)
                    postLocked(.signal, to: objects[index], &context)
                case 2:
                    // Nothing is pending for it: the wait goes on.
                    postLocked(.signal, to: objects[index], &context)
                default:
                    // One at a time, so that each is counted.
                    if !answers(objects[index], sent: 0, tokens: tokens[index], &context) { isRight = false }
                    tokens[index] += 1
                    objects[index].object.mail.withLock(&context) { mail, spinning in
                        mail.hasToken = true
                        mail.waiters.wakeOne(&spinning)
                    }
                }
            }
            for index in 0..<attenders where !answers(objects[index], sent: sent[index], tokens: tokens[index], &context) {
                log("    attender \(index): not answered, \(sent[index]) sent and \(tokens[index]) tokens")
                isRight = false
            }
            if !isRight { break }
        }
        // Also one that sleeps on for want of a wake-up.
        for index in 0..<attenders {
            postLocked(.end, to: objects[index], &context)
        }
    }

    start(0, &context)
    return isRight
}

/// Without arm64's `fenceAfterOrderedStore`, one of the first 4,000 was lost each time.
private var closePosts: UInt64 { 20_000 }

/// Posts to a thread just as it goes back to its wait: either the poster sees the wait, or the
/// thread sees the post. The pause between its answer and the next post grows from nothing to
/// longer than its way there, over and over.
@inline(never) private func testClosePosts(_ context: inout Sleepable) -> Bool {
    guard let object = Ref(TestProgram(closeAttender)) else { panic("no memory for a test") }
    do throws(Errno) {
        let handle = try spawn(Attender.self, object.share(), ThreadName("close attender"), priority: 120, &context)
        while object.object.thread.load(ordering: .acquiring) == 0 {
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 20_000, &context)
        }
        var number: UInt64 = 0
        var isRight = true
        while isRight && number < closePosts {
            number += 1
            object.object.sent.store(number, ordering: .sequentiallyConsistent)
            postLocked(.signal, to: object, &context)
            let deadline = platform.value.now() &+ 2 * platform.value.frequency
            while object.object.seen.load(ordering: .acquiring) < number {
                if platform.value.now() > deadline {
                    log("    post \(number) was not answered")
                    isRight = false
                    break
                }
            }
            for _ in 0..<number % 1024 { _ = object.object.thread.load(ordering: .relaxed) }
        }
        postLocked(.end, to: object, &context)
        handle.join(&context)
        return isRight
    } catch {
        panic("spawn: error \(error.rawValue)")
    }
}

private func testAttentions(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    do throws(Errno) {
        try shared.start(SleepLock(0))
        try processLock.start(SpinLock(Posted()))
    } catch {
        panic("no locks: error \(error.rawValue)")
    }
    let setting = loader.number(of: "debug.kane.preempt_seed") ?? 0
    setPreemptSeed(0)
    report("posts to threads that wait", testAttention(1, &context))
    report("posts to a thread that goes to its wait", testClosePosts(&context))
    let seed = setting != 0 ? setting : platform.value.now() | 1
    log("  with random preemption, seed \(seed)")
    setPreemptSeed(seed)
    report("posts to threads that wait", testAttention(seed, &context))
    setPreemptSeed(setting)
    log("    \(interruptions.load(ordering: .relaxed)) interruptions, \(timeouts.load(ordering: .relaxed)) time-outs")
    report("waits were interrupted and timed out",
           interruptions.load(ordering: .relaxed) > 0 && timeouts.load(ordering: .relaxed) > 0
               && failures.load(ordering: .relaxed) == 0)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testPrograms(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    do throws(Errno) { try programs.start(Programs()) } catch { panic("no programs: error \(error.rawValue)") }
    var isRefused = false
    do throws(Errno) { _ = try Programs<TestProgram>() } catch { isRefused = error == .EBUSY }
    report("there is one kind of program", isRefused)
    // This thread has none.
    check(!hasProgram() && programs.value.withCurrent { $0.number } == nil)

    let count: UInt64 = 100
    for number in 0..<count {
        guard let object = Ref(TestProgram(number)) else { continue }
        do throws(Errno) {
            // Joined, so the thread's end is seen though `run` has not returned.
            try spawn(Runner.self, object, ThreadName("program", Int(number)), priority: 120, &context).join(&context)
            returned.wrappingAdd(1, ordering: .relaxed)
        } catch {
            check(false)
        }
    }
    while reapedThreads() < endedThreads() { sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context) }
    report("threads that end without returning",
           begun.load(ordering: .relaxed) == count && returned.load(ordering: .relaxed) == count
               && freed.load(ordering: .relaxed) == count && failures.load(ordering: .relaxed) == 0)
    testAttentions(loader, &context)
}
