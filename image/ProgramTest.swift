// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core
import KernelFoundation
import Synchronization

// Threads that have a program's object, and end without returning (docs/lld/syscall-path.md,
// The program thread's record). Nothing runs in user mode here.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private let begun = Atomic<UInt64>(0)
private let returned = Atomic<UInt64>(0)
private let freed = Atomic<UInt64>(0)
private let failures = Atomic<UInt64>(0)

private func check(_ isRight: Bool) {
    if !isRight { failures.wrappingAdd(1, ordering: .relaxed) }
}

/// It stands for `services/process`'s until that is built.
private struct TestProgram: ~Copyable, ProgramObject {
    let references = RefCount()
    let number: UInt64
    init(_ number: UInt64) { self.number = number }
    deinit { freed.wrappingAdd(1, ordering: .relaxed) }

    static func lookAtAttention(_ object: borrowing TestProgram, _ context: inout Sleepable) -> Look {
        sleepThread(until: platform.value.now(), &context)
        return object.number % 2 == 0 ? .waitAgain : .interrupted(restart: object.number % 4 == 1)
    }
    static func returnToUser(_ object: borrowing TestProgram, _ context: inout Sleepable) -> Boundary {
        object.number % 2 == 0 ? .goOn : .neverAgain
    }
}

private let programs = Late<Programs<TestProgram>>()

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

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testPrograms(_ context: inout Sleepable) {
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
}
