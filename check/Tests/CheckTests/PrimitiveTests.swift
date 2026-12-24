// SPDX-License-Identifier: BSD-2-Clause
// Locks, sleeping, interrupts, races and the operations themselves.
import Check
import Testing

/// Threads take a ticket, wait for their turn and add one to a plain counter.
private func ticketLock(threads: Int) -> (Model) -> Void {
    { m in
        let next: Atomic<UInt32> = m.atomic("next")
        let owner: Atomic<UInt32> = m.atomic("owner")
        let counter: Plain<UInt64> = m.plain("counter")
        for _ in 0..<threads {
            m.thread {
                let ticket: UInt32
                if m.mutated("split draw") {
                    ticket = next.load(ordering: .relaxed)
                    next.store(ticket + 1, ordering: .relaxed)
                } else {
                    ticket = next.wrappingAdd(1, ordering: .relaxed).oldValue
                }
                owner.wait(ordering: m.mutated("relaxed lock") ? .relaxed : .acquiring) { $0 == ticket }
                counter.store(counter.load() + 1)
                owner.store(ticket + 1, ordering: m.mutated("relaxed unlock") ? .relaxed : .releasing)
            }
        }
        m.atEnd { counter.value == UInt64(threads) ? nil : "the counter is \(counter.value)" }
    }
}

/// A sleeper says it sleeps and looks once more; a waker sets the flag and wakes
/// it if it said so. Each side stores, then reads the other: store buffering.
private func sleeping(_ m: Model) {
    let ready: Atomic<UInt32> = m.atomic("ready")
    let asleep: Atomic<UInt32> = m.atomic("asleep")
    let sleeper = m.thread("sleeper") {
        if m.mutated("look first") {
            if ready.load(ordering: .acquiring) == 0 {
                asleep.store(1, ordering: .relaxed)
                m.park()
            }
        } else {
            asleep.store(1, ordering: .relaxed)
            m.fence(.sequentiallyConsistent)
            if ready.load(ordering: .acquiring) == 0 { m.park() }
        }
    }
    m.thread("waker") {
        ready.store(1, ordering: .releasing)
        m.fence(.sequentiallyConsistent)
        if asleep.load(ordering: .relaxed) == 1 { m.unpark(sleeper) }
    }
}

/// A thread and its CPU's interrupt handler take the same lock.
private func sharedWithInterrupt(_ m: Model) {
    let lock = m.lock("queue")
    let count: Plain<UInt32> = m.plain("count")
    let thread = m.thread {
        let wereOn = m.mutated("interrupts left on") ? true : m.disableInterrupts()
        lock.withLock { count.store(count.load() + 1) }
        m.restoreInterrupts(wereOn)
    }
    m.interrupt(on: thread, times: 1) {
        lock.withLock { count.store(count.load() + 1) }
    }
    m.atEnd { count.value == 2 ? nil : "the count is \(count.value)" }
}

/// A CPU's own counter, changed by its thread and its handler.
private func perCPU(_ m: Model) {
    let count: Plain<UInt32> = m.plain("count")
    let thread = m.thread {
        if m.mutated("no mask") {
            count.store(count.load() + 1)
        } else {
            m.withInterruptsOff { count.store(count.load() + 1) }
        }
    }
    m.interrupt(on: thread, times: 1) { count.store(count.load() + 1) }
    m.atEnd { count.value == 2 ? nil : "the count is \(count.value)" }
}

/// One CPU asks another to do something, by interrupt, and waits for it.
private func shootdown(_ m: Model) {
    let entry: Atomic<UInt64> = m.atomic("entry", 1)
    let done: Atomic<UInt32> = m.atomic("done")
    let cached: Plain<UInt64> = m.plain("cached", 1)
    let target = 1
    m.thread("initiator") {
        entry.store(0, ordering: .relaxed)
        m.sendInterrupt(to: target, ordering: m.mutated("relaxed send") ? .relaxed : .releasing)
        done.wait(ordering: .acquiring) { $0 == 1 }
        m.expect(cached.load() == 0, "the old entry is still cached")
    }
    m.thread("target") {}
    m.interrupt(on: target) {
        cached.store(entry.load(ordering: .relaxed))
        done.store(1, ordering: m.mutated("relaxed acknowledge") ? .relaxed : .releasing)
    }
}

struct PrimitiveTests {
    @Test func ticketLockIsRight() {
        verify("ticket lock, 2 threads", ticketLock(threads: 2))
        verify("ticket lock, 3 threads", ticketLock(threads: 3))
    }

    @Test func brokenTicketLocksFail() {
        verify("ticket lock, split draw", .race, plant: Plant(["split draw"]), ticketLock(threads: 2))
        verify("ticket lock, relaxed lock", .race, plant: Plant(["relaxed lock"]), ticketLock(threads: 2))
        verify("ticket lock, relaxed unlock", .race, plant: Plant(["relaxed unlock"]), ticketLock(threads: 2))
        for t in 0..<2 {
            verify("ticket lock, T\(t) does not acquire", .race, plant: Plant(weakened: [t: [.acquire]]), ticketLock(threads: 2))
            verify("ticket lock, T\(t) does not release", .race, plant: Plant(weakened: [t: [.release]]), ticketLock(threads: 2))
        }
    }

    @Test func lostWakeUps() {
        verify("sleep and wake", sleeping)
        verify("lost wake-up: looked before saying", .deadlock, plant: Plant(["look first"]), sleeping)
        for t in 0..<2 {
            verify("lost wake-up: fence \(t) gone", .deadlock, plant: Plant(weakened: [t: [.fences]]), sleeping)
        }
    }

    @Test func deadlock() {
        func model(_ m: Model) {
            let a = m.lock("a"), b = m.lock("b")
            m.thread { a.withLock { b.withLock {} } }
            m.thread {
                if m.mutated("other order") {
                    b.withLock { a.withLock {} }
                } else {
                    a.withLock { b.withLock {} }
                }
            }
        }
        verify("lock order", model)
        let result = verify("lock order reversed", .deadlock, plant: Plant(["other order"]), model)
        #expect(result.why.contains("T0 wants b, held by T1"))
        #expect(result.trace == ["T0: lock a", "T1: lock b"])
    }

    @Test func interruptTakesAHeldLock() {
        verify("lock with interrupts off", sharedWithInterrupt)
        let result = verify("interrupt takes a held lock", .deadlock, plant: Plant(["interrupts left on"]), sharedWithInterrupt)
        #expect(result.why.contains("(interrupt) wants queue, held by T0"))
    }

    @Test func interruptRacesWithItsThread() {
        verify("per-CPU count, masked", perCPU)
        verify("per-CPU count, not masked", .race, plant: Plant(["no mask"]), perCPU)
    }

    @Test func interruptSentToAnotherCPU() {
        verify("shootdown", shootdown)
        verify("shootdown, relaxed send", .assertion, plant: Plant(["relaxed send"]), shootdown)
        verify("shootdown, relaxed acknowledge", .race, plant: Plant(["relaxed acknowledge"]), shootdown)
    }

    @Test func dataRace() {
        let result = verify("two plain increments", .race) { m in
            let count: Plain<UInt8> = m.plain("count")
            for _ in 0..<2 { m.thread { count.store(count.load() &+ 1) } }
        }
        #expect(result.why.contains("data race on count"))
        verify("plain reads only") { m in
            let count: Plain<UInt8> = m.plain("count")
            for _ in 0..<2 { m.thread { _ = count.load() } }
        }
        verify("under a lock") { m in
            let lock = m.lock("lock")
            let count: Plain<UInt8> = m.plain("count")
            for _ in 0..<3 { m.thread { lock.withLock { count.store(count.load() &+ 1) } } }
            m.atEnd { count.value == 3 ? nil : "lost" }
        }
    }

    /// Every operation, at every size, wraps as the machine's does.
    @Test func operations() {
        func model<Value: Word>(_ type: Value.Type) -> (Model) -> Void {
            { m in
                let x: Atomic<Value> = m.atomic("x", Value.max)
                m.thread {
                    m.expect(x.wrappingAdd(2, ordering: .relaxed) == (Value.max, 1), "add")
                    m.expect(x.wrappingSubtract(2, ordering: .acquiring) == (1, Value.max), "subtract")
                    m.expect(x.bitwiseAnd(6, ordering: .releasing) == (Value.max, 6), "and")
                    m.expect(x.bitwiseOr(1, ordering: .acquiringAndReleasing) == (6, 7), "or")
                    m.expect(x.exchange(3, ordering: .sequentiallyConsistent) == 7, "exchange")
                    m.expect(x.compareExchange(expected: 9, desired: 4, ordering: .relaxed) == (false, 3), "compare, other")
                    m.expect(x.compareExchange(expected: 3, desired: 4, ordering: .relaxed) == (true, 3), "compare, same")
                    m.expect(x.load(ordering: .relaxed) == 4, "load")
                }
            }
        }
        verify("8 bits", model(UInt8.self))
        verify("32 bits", model(UInt32.self))
        verify("64 bits", model(UInt64.self))
    }

    @Test func updatesAreAtomic() {
        verify("three adds") { m in
            let x: Atomic<UInt32> = m.atomic("x")
            for _ in 0..<3 { m.thread { x.wrappingAdd(1, ordering: .relaxed) } }
            m.atEnd { x.value == 3 ? nil : "an add was lost: \(x.value)" }
        }
        verify("one compare-exchange wins") { m in
            let x: Atomic<UInt32> = m.atomic("x")
            var won = [false, false]
            for t in 0..<2 {
                m.thread { won[t] = x.compareExchange(expected: 0, desired: 1, ordering: .relaxed).exchanged }
            }
            m.atEnd { won[0] != won[1] ? nil : "won: \(won)" }
        }
    }

    @Test func weakCompareExchange() {
        func model(_ m: Model) {
            let x: Atomic<UInt32> = m.atomic("x")
            m.thread {
                if m.mutated("no retry") {
                    _ = x.weakCompareExchange(expected: 0, desired: 1, successOrdering: .relaxed, failureOrdering: .relaxed)
                } else {
                    while !x.weakCompareExchange(expected: 0, desired: 1, successOrdering: .relaxed, failureOrdering: .relaxed).exchanged {}
                }
            }
            m.atEnd { x.value == 1 ? nil : "not set" }
        }
        verify("weak, in a loop", model)
        verify("weak, once", .assertion, plant: Plant(["no retry"]), model)
    }

    @Test func checkerRefusesToProveNothing() {
        verify("unknown mutation", .misuse, plant: Plant(["no such bug"]), ticketLock(threads: 2))
        verify("weakening that does nothing", .misuse, plant: Plant(weakened: [0: [.sequential]]), ticketLock(threads: 2))
        verify("a loop of loads never ends", .tooDeep) { m in
            let x: Atomic<UInt32> = m.atomic("x")
            m.thread { x.store(1, ordering: .relaxed) }
            m.thread { while x.load(ordering: .relaxed) == 0 {} }
        }
    }

    @Test func traceNamesWhatHappened() {
        let result = verify("trace", .assertion) { m in
            let flag: Atomic<UInt32> = m.atomic("flag")
            let data: Atomic<UInt32> = m.atomic("data")
            m.thread("writer") {
                data.store(1, ordering: .relaxed)
                flag.store(1, ordering: .relaxed)
            }
            m.thread("reader") {
                if flag.load(ordering: .acquiring) == 1 { m.expect(data.load(ordering: .relaxed) == 1, "old data") }
            }
        }
        #expect(result.trace == [
            "T0 writer: store data = 1 relaxed",
            "T0 writer: store flag = 1 relaxed",
            "T1 reader: load flag -> 1 acquire",
            "T1 reader: load data -> 0 relaxed (old: the newest is 1)",
        ])
    }
}
