// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Check
import CheckedWorld
import Core
import KernelFoundation
import Testing

// The foundation calls up for these.
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) { memory.deallocate() }
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}

/// Code as the kernel would have it: generic over the world.
private struct Counter<W: World>: ~Copyable {
    let world: W
    let lock: W.Lock
    let count: W.Plain
    let isDone: W.Word

    init(_ world: W) {
        self.world = world
        lock = world.makeLock("lock", .object)
        count = world.makePlain("count", 0)
        isDone = world.makeWord("isDone", 0)
    }

    func increment<C: Context & ~Copyable>(_ context: inout C) {
        world.withLock(lock, &context) { _ in count.store(count.load() + 1) }
        _ = isDone.add(1, .releasing)
    }

    func incrementMaskedOnly() {
        world.masked { _ in count.store(count.load() + 1) }
        _ = isDone.add(1, .releasing)
    }

    func total() -> UInt64 {
        world.wait(isDone) { $0 == 2 }
        return count.load()
    }
}

/// So that closures of the model can share it.
private final class Shared<Value: ~Copyable> {
    let value: Value
    init(_ value: consuming Value) { self.value = value }
}

@Suite struct WorldTests {
    private func counting(_ first: @escaping (borrowing Counter<CheckedWorld>) -> Void) -> Report {
        Checker.check("counter") { model in
            let shared = Shared(Counter(CheckedWorld(model)))
            model.thread { first(shared.value) }
            model.thread {
                var context = Sleepable()
                shared.value.increment(&context)
            }
            model.thread { model.expect(shared.value.total() == 2, "one is lost") }
        }
    }

    @Test func genericCodeRunsInTheChecker() {
        let right = counting { counter in
            var context = Sleepable()
            counter.increment(&context)
        }
        #expect(right.failure == nil, "\(right)")
        // Masked interrupts guard nothing from another CPU.
        let wrong = counting { $0.incrementMaskedOnly() }
        #expect(wrong.failure == .race, "\(wrong)")
    }

    @Test func aPinnedThreadIsNotPreempted() {
        for pins in [true, false] {
            let report = Checker.check("pinned") { model in
                let world = CheckedWorld(model)
                let a = 0, b = 1
                let word = world.makeWord("word", 0)
                _ = model.stoppedThread("a") {
                    var context = Sleepable()
                    if pins {
                        world.pinned(&context) { _ in
                            word.store(1, .relaxed)
                            model.expect(word.exchange(0, .relaxed) == 1, "someone was here")
                        }
                    } else {
                        word.store(1, .relaxed)
                        model.expect(word.exchange(0, .relaxed) == 1, "someone was here")
                    }
                    model.disableInterrupts()
                }
                _ = model.stoppedThread("b", mayRemain: { true }) {
                    word.store(2, .relaxed)
                    model.exit(to: a)
                }
                model.makeCPU(first: a)
                model.interrupt(onCPU: 0, times: 1) {}
                model.afterInterrupt { if !world.isPinned(a) { model.switchTo(b) } }
            }
            #expect(report.failure == (pins ? nil : .assertion), "\(report)")
        }
    }
}
