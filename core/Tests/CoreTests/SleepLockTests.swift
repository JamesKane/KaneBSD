// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// Counts readers on the host, where nobody can sleep: it notes what was asked.
private final class HostReaders: ReaderCount {
    typealias World = HostWorld

    let host: HostWorld
    let count: HostWord
    var wakeUps = 0
    var waits: [Bool] = []

    init(_ world: HostWorld) {
        host = world
        count = world.makePlain("readers", 0)
    }

    func change(_ context: inout Sleepable, _ body: (borrowing HostWord) -> Bool) {
        if body(count) { wakeUps += 1 }
    }
    func sleep(_ context: inout Sleepable, until isDone: (borrowing HostWord) -> Bool) {
        waits.append(isDone(count))
    }
}

@Suite struct SleepLockTests {
    private let world = HostWorld()

    init() { world.addCpu() }

    @Test func takenAndReleasedWithoutAnother() {
        var context = Sleepable()
        let thread = world.addThread()
        world.state.current[0] = thread
        let lock = SleepLockWord(world)
        for _ in 0..<3 {
            lock.take(world, 16, &context) { _, _, _ in }
            #expect(lock.owner == thread && lock.word.load(.relaxed) == thread.rawValue)
            lock.release(world, 16, &context)
            #expect(lock.word.load(.relaxed) == 0 && lock.owner == .none)
        }
        #expect(world.state.held.isEmpty)
    }

    /// The lock became free between the last look and the lending lock.
    @Test func takenUnderTheLendingLockWhenFree() {
        var context = Sleepable()
        let thread = world.addThread()
        world.state.current[0] = thread
        let lock = SleepLockWord(world)
        let queued = world.withLock(world.lending.lock, &context) { lock.queue(world, 16, thread, &$0) }
        #expect(queued == .taken && lock.word.load(.relaxed) == thread.rawValue)
        #expect(world[thread].wait.load() == WaitState.none.rawValue)
    }

    @Test func aSleeperSaysWhatItWaitsFor() {
        var context = Sleepable()
        let owner = world.addThread(), other = world.addThread()
        world.state.current[0] = owner
        let lock = SleepLockWord(world, reason: "vnode")
        lock.take(world, 16, &context) { _, _, _ in }
        let queued = world.withLock(world.lending.lock, &context) { lock.queue(world, 16, other, &$0) }
        #expect(queued == .queued && lock.word.load(.relaxed) == owner.rawValue | 1 && lock.owner == owner)
        #expect(world[other].wait.load() == WaitState.waiting.rawValue)
        #expect(world[other].state.load() == ThreadState.waiting.rawValue)
        // "vnode", the first character in the low byte.
        #expect(world[other].reason.load() == 0x65_646f_6e76)
    }

    @Test func aWriterWaitsForTheReadersAndTheLastWakesIt() {
        var context = Sleepable()
        let reader = world.addThread(), writer = world.addThread()
        let steps = SharedLockSteps<HostReaders>(world)
        let readers = HostReaders(world)
        world.state.current[0] = reader
        for _ in 0..<2 { steps.enterShared(world, readers, 16, &context) { _, _, _ in } }
        // A reader gives the gate back.
        #expect(readers.count.load() == 2 && steps.gate.owner == .none)
        world.state.current[0] = writer
        steps.enterExclusive(world, readers, 16, &context) { _, _, _ in }
        #expect(readers.waits == [false] && steps.gate.owner == writer)
        steps.leaveShared(readers, &context)
        #expect(readers.wakeUps == 0)
        steps.leaveShared(readers, &context)
        #expect(readers.wakeUps == 1 && readers.count.load() == 0)
        steps.leaveExclusive(world, 16, &context)
        #expect(steps.gate.owner == .none)
        steps.enterExclusive(world, readers, 16, &context) { _, _, _ in }
        #expect(readers.waits == [false, true])
    }

    @Test func whoOnlyTriesNeverWaits() {
        var context = Sleepable()
        let one = world.addThread(), two = world.addThread()
        let steps = SharedLockSteps<HostReaders>(world)
        let readers = HostReaders(world)
        func attempt(_ thread: ThreadRef, exclusive: Bool) -> Bool {
            world.state.current[0] = thread
            return exclusive ? steps.tryEnterExclusive(world, readers, 16, &context)
                : steps.tryEnterShared(world, readers, 16, &context)
        }
        // Readers beside readers, and no writer beside them. A failure leaves nothing behind.
        #expect(attempt(one, exclusive: false) && attempt(two, exclusive: false))
        #expect(!attempt(two, exclusive: true))
        #expect(readers.count.load() == 2 && steps.gate.owner == .none)
        steps.leaveShared(readers, &context)
        steps.leaveShared(readers, &context)
        // A writer beside nobody.
        #expect(attempt(one, exclusive: true) && steps.gate.owner == one)
        #expect(!attempt(two, exclusive: false) && !attempt(two, exclusive: true))
        #expect(readers.count.load() == 0 && steps.gate.owner == one)
        world.state.current[0] = one
        steps.leaveExclusive(world, 16, &context)
        #expect(steps.gate.owner == .none && readers.waits.isEmpty && world.state.held.isEmpty)
    }
}
