// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// Who holds and who waits for which lock, and each priority worked out from scratch.
private struct Model {
    let base: [UInt64]
    var owner: [Int?]
    /// In the order of arrival.
    var waiters: [[Int]]

    init(base: [UInt64], locks: Int) {
        self.base = base
        owner = Array(repeating: nil, count: locks)
        waiters = Array(repeating: [], count: locks)
    }

    func waitsFor(_ thread: Int) -> Int? { waiters.indices.first { waiters[$0].contains(thread) } }

    func priority(_ thread: Int) -> UInt64 {
        var best = base[thread]
        for lock in owner.indices where owner[lock] == thread {
            for waiter in waiters[lock] { best = min(best, priority(waiter)) }
        }
        return best
    }

    /// Whether `thread`, waiting for `lock`, would wait for itself.
    func closes(_ thread: Int, _ lock: Int) -> Bool {
        var next = owner[lock]
        while let at = next {
            if at == thread { return true }
            next = waitsFor(at).flatMap { owner[$0] }
        }
        return false
    }

    /// The best waiter, the first to arrive among equals.
    func best(_ lock: Int) -> Int {
        let priorities = waiters[lock].map { priority($0) }
        return waiters[lock][priorities.firstIndex(of: priorities.min()!)!]
    }
}

/// The kernel's words, as `SleepLockWord` and the lending code leave them.
private struct Machine {
    let world = HostWorld()
    let threads: [ThreadRef]
    var locks: [UnsafeMutablePointer<SleepLockWord<HostWorld>>] = []

    init(priorities: [UInt64], locks count: Int) {
        world.addCpu()
        threads = priorities.map { [world] in world.addThread(priority: UInt8($0)) }
        for _ in 0..<count {
            let place = UnsafeMutablePointer<SleepLockWord<HostWorld>>.allocate(capacity: 1)
            place.initialize(to: SleepLockWord(world, spins: 3))
            locks.append(place)
        }
    }

    /// Far from any thread's number.
    static func number(_ lock: Int) -> UInt64 { 0x1000 + UInt64(lock) * 16 }

    func underLending<R>(_ body: (inout Spinning) -> R) -> R {
        var context = Sleepable()
        return world.withLock(world.lending.lock, &context, body)
    }

    /// The thread is picked. One that was woken stays in the run queue until then, so
    /// priorities are changed there too.
    func run(_ thread: Int) {
        let ref = threads[thread]
        if world[ref].queuedOn.load(.relaxed) != CpuField.none {
            world[cpu: 0].queue.remove(world, ref, priority: world[ref].queuedPriority.load())
            world[ref].queuedOn.store(CpuField.none, .relaxed)
        }
        world.state.current[0] = ref
    }

    func queue(_ thread: Int, _ lock: Int) -> SleepLockWord<HostWorld>.Queued {
        run(thread)
        return underLending { locks[lock].pointee.queue(world, Self.number(lock), threads[thread], &$0) }
    }

    func take(_ thread: Int, _ lock: Int) {
        run(thread)
        var context = Sleepable()
        locks[lock].pointee.take(world, Self.number(lock), &context) { _, _, _ in }
    }

    func release(_ thread: Int, _ lock: Int) {
        run(thread)
        var context = Sleepable()
        locks[lock].pointee.release(world, Self.number(lock), &context)
    }

    /// Every word says what the model says.
    func agrees(_ model: Model) -> Bool {
        for (index, thread) in threads.enumerated() {
            let waits = model.waitsFor(index)
            let isQueued = world[thread].queuedOn.load(.relaxed) != CpuField.none
            if isQueued && world[thread].queuedPriority.load() != model.priority(index) { return false }
            if world[thread].priority.load() != model.priority(index) { return false }
            if world[thread].blockedOn.load() != waits.map(Self.number) ?? 0 { return false }
            if world[thread].lendsTo.load() != waits.map({ threads[model.owner[$0]!].rawValue }) ?? 0 { return false }
            var lenders: [UInt64] = []
            var previous: UInt64 = 0
            var at = world[thread].firstLender.load()
            while at != 0 {
                if world[ThreadRef(at)].lenderPrevious.load() != previous || lenders.count > threads.count { return false }
                lenders.append(at)
                previous = at
                at = world[ThreadRef(at)].lenderNext.load()
            }
            // The waiters of each lock it holds, the newest first.
            for lock in model.owner.indices where model.owner[lock] == index {
                let listed = lenders.filter { world[ThreadRef($0)].blockedOn.load() == Self.number(lock) }
                if listed != model.waiters[lock].reversed().map({ threads[$0].rawValue }) { return false }
            }
            let owed = model.owner.indices.filter { model.owner[$0] == index }.map { model.waiters[$0].count }.reduce(0, +)
            if lenders.count != owed { return false }
        }
        for lock in model.owner.indices {
            let owner = model.owner[lock].map { threads[$0].rawValue } ?? 0
            let bit: UInt64 = model.waiters[lock].isEmpty ? 0 : 1
            if locks[lock].pointee.word.load(.relaxed) != owner | bit { return false }
        }
        return true
    }
}

/// A generator that a seed repeats.
private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}

@Suite struct LendingTests {
    /// Random takes and releases, with chains, closed chains and equal priorities.
    @Test(arguments: [(3, 2), (8, 4), (16, 10), (40, 12)]) func agreesWithTheSlowModel(_ size: (threads: Int, locks: Int)) throws {
        var random = Random(state: UInt64(size.threads))
        var closed = 0, handed = 0, chains = 0
        for _ in 0..<50 {
            // Few priorities, so that there are many equals.
            let base = (0..<size.threads).map { _ in UInt64.random(in: 1...6, using: &random) * 10 }
            var model = Model(base: base, locks: size.locks)
            let machine = Machine(priorities: base, locks: size.locks)
            for _ in 0..<600 {
                // Only a thread that does not wait can do anything.
                let thread = Int.random(in: 0..<size.threads, using: &random)
                if model.waitsFor(thread) != nil { continue }
                let held = model.owner.indices.filter { model.owner[$0] == thread }
                if !held.isEmpty && Int.random(in: 0..<3, using: &random) == 0 {
                    let lock = held.randomElement(using: &random)!
                    if model.waiters[lock].isEmpty {
                        model.owner[lock] = nil
                    } else {
                        let next = model.best(lock)
                        model.owner[lock] = next
                        model.waiters[lock].removeAll { $0 == next }
                        handed += 1
                        machine.world[machine.threads[next]].state.store(ThreadState.waiting.rawValue)
                        machine.release(thread, lock)
                        #expect(machine.world[machine.threads[next]].wait.load() == WaitState.woken.rawValue)
                        #expect(machine.world[machine.threads[next]].state.load() == ThreadState.ready.rawValue)
                        // As the sleeper does when it runs again.
                        machine.world[machine.threads[next]].wait.store(WaitState.none.rawValue)
                        try #require(machine.agrees(model))
                        continue
                    }
                    machine.release(thread, lock)
                } else {
                    let lock = Int.random(in: 0..<size.locks, using: &random)
                    if let owner = model.owner[lock] {
                        if owner == thread {
                            #expect(machine.queue(thread, lock) == .takenTwice)
                        } else if model.closes(thread, lock) {
                            #expect(machine.queue(thread, lock) == .closed(owner: machine.threads[owner]))
                            closed += 1
                        } else {
                            if model.waitsFor(owner) != nil { chains += 1 }
                            model.waiters[lock].append(thread)
                            #expect(machine.queue(thread, lock) == .queued)
                        }
                        // The kernel panics, and leaves the bit. Take it back.
                        if model.waiters[lock].isEmpty {
                            machine.locks[lock].pointee.word.store(machine.threads[owner].rawValue, .relaxed)
                        }
                    } else {
                        model.owner[lock] = thread
                        machine.take(thread, lock)
                    }
                }
                try #require(machine.agrees(model))
            }
        }
        #expect(handed > 100 && closed > 0 && chains > 0)
    }

    @Test func theBestWaiterGetsTheLockAndTheOldestAmongEquals() {
        let machine = Machine(priorities: [200, 150, 100, 100], locks: 1)
        machine.take(0, 0)
        for thread in 1...3 { #expect(machine.queue(thread, 0) == .queued) }
        #expect(machine.world[machine.threads[0]].priority.load() == 100)
        var order: [Int] = []
        var owner = 0
        for _ in 0..<3 {
            machine.release(owner, 0)
            let next = machine.locks[0].pointee.owner
            owner = machine.threads.firstIndex(of: next)!
            order.append(owner)
            machine.world[next].wait.store(WaitState.none.rawValue)
        }
        #expect(order == [2, 3, 1])
        machine.release(owner, 0)
        #expect(machine.locks[0].pointee.word.load(.relaxed) == 0)
        #expect(machine.threads.map { machine.world[$0].priority.load() } == [200, 150, 100, 100])
    }

    @Test func aClosedChainIsToldStepByStep() {
        let machine = Machine(priorities: [30, 20, 10], locks: 3)
        for thread in 0..<3 { machine.take(thread, thread) }
        #expect(machine.queue(0, 1) == .queued)
        #expect(machine.queue(1, 2) == .queued)
        // The chain has lent to its end.
        #expect(machine.threads.map { machine.world[$0].priority.load() } == [30, 20, 10])
        #expect(machine.queue(2, 0) == .closed(owner: machine.threads[0]))
        var steps: [[UInt64]] = []
        Exec(machine.world).closedChain(machine.threads[2], to: machine.threads[0], for: Machine.number(0)) {
            steps.append([$0.rawValue, $1, $2.rawValue])
        }
        let t = machine.threads.map(\.rawValue)
        #expect(steps == [[t[2], Machine.number(0), t[0]], [t[0], Machine.number(1), t[1]], [t[1], Machine.number(2), t[2]]])
    }

    @Test func aPriorityGoesAlongAChainAndBack() {
        let machine = Machine(priorities: [200, 180, 160, 100], locks: 3)
        for thread in 0..<3 { machine.take(thread, thread) }
        #expect(machine.queue(1, 0) == .queued)
        #expect(machine.queue(2, 1) == .queued)
        #expect(machine.queue(3, 2) == .queued)
        #expect(machine.threads.map { machine.world[$0].priority.load() } == [100, 100, 100, 100])
        machine.release(0, 0)
        #expect(machine.threads.map { machine.world[$0].priority.load() } == [200, 100, 100, 100])
    }
}
