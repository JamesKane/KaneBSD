// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import KernelFoundation

// The lock that sleeps (docs/lld/threads.md, Locks that sleep). Its word holds the owner's
// thread, and one bit for *contested*. Threads are at even addresses, so bit 0 is free.
//
// While the bit is set, only the lending lock lets anyone change the word, and so the owner,
// which cannot release without it, is there for whoever holds it.
//
// QEMU does not check the orders of memory here. The checker's models are what is to do that.

/// The word of a sleep lock, and the ways to take and release it, in any world. `number` is
/// what the lending code knows the lock by, and is the same as long as anyone uses the lock.
public struct SleepLockWord<W: ExecWorld>: ~Copyable {
    public static var contested: UInt64 { 1 }
    /// A few microseconds of pauses on a PC. How long it is elsewhere is not measured.
    public static var defaultSpins: Int { 200 }

    public let word: W.Word
    /// How often to look again before sleeping. A model makes it small.
    private let spins: Int
    /// What a sleeper shows as its `reason`.
    private let reason: UInt64

    public init(_ world: W, reason: StaticString = "lock", spins: Int = defaultSpins) {
        word = world.makeWord("sleep lock", 0)
        self.spins = spins
        self.reason = waitReason(reason)
    }

    /// May be out of date at once, unless it is the caller.
    public var owner: ThreadRef { ThreadRef(word.load(.relaxed) & ~Self.contested) }

    /// `report` is called for each step of a chain of waiting that closes, before the panic.
    public func take(
        _ world: W, _ number: UInt64, _ context: inout Sleepable,
        report: (_ waiter: ThreadRef, _ lock: UInt64, _ owner: ThreadRef) -> Void
    ) {
        let me = world.currentThread()
        // Nobody would be 0, which is *free*.
        precondition(me != .none, "a sleep lock before there are threads")
        // Acquiring: sees what the last owner wrote before it released.
        if word.compareExchange(0, me.rawValue, .acquiring) { return }
        // The owner is not looked at: it may be gone already.
        for _ in 0..<spins {
            let value = word.load(.relaxed)
            if value == 0 {
                // Acquiring: as above.
                if word.compareExchange(0, me.rawValue, .acquiring) { return }
            } else if value & Self.contested != 0 {
                break
            }
            processor_pause()
        }
        var isQueued = false
        _ = world.withLock(world.lending.lock, &context, thenMasked: { mustSleep, masked in
            if mustSleep { Exec(world).reschedule(.block, &masked) }
        }) { spinning in
            switch queue(world, number, me, &spinning) {
            case .taken:
                break
            case .queued:
                isQueued = true
            case .takenTwice:
                panic("a sleep lock is taken twice by its owner")
            case .closed(let owner):
                Exec(world).closedChain(me, to: owner, for: number, report)
                panic("a chain of threads that wait for sleep locks closes")
            }
            return isQueued
        }
        guard isQueued else { return }
        // Only the releaser wakes it, after it has written the word. What it wrote is seen
        // through the lock of the run queue, so this is relaxed.
        precondition(world[me].wait.load(.relaxed) == WaitState.woken.rawValue)
        world[me].wait.store(WaitState.none.rawValue, .relaxed)
    }

    /// Takes the lock if it is free, and never waits. So it may be used in any order.
    public func tryTake(_ world: W) -> Bool {
        let me = world.currentThread()
        precondition(me != .none, "a sleep lock before there are threads")
        // Acquiring: as in `take`.
        return word.compareExchange(0, me.rawValue, .acquiring)
    }

    /// What `queue` found.
    public enum Queued: Equatable {
        /// It was free by then, and is the caller's.
        case taken
        /// The caller lends to the owner, and has to sleep.
        case queued
        case takenTwice
        /// Waiting for `owner` would close a chain.
        case closed(owner: ThreadRef)
    }

    /// The step of `take` that is made under the lending lock: everything but the sleeping.
    /// `me` is the current thread.
    public func queue(_ world: W, _ number: UInt64, _ me: ThreadRef, _ spinning: inout Spinning) -> Queued {
        // One step, so there is no look that could be out of date. Acquiring: the lock may be
        // free by now.
        let old = word.or(Self.contested, .acquiring)
        if old == 0 {
            // Nobody else changes a word with the bit set while the lending lock is held.
            word.store(me.rawValue, .relaxed)
            return .taken
        }
        let owner = ThreadRef(old & ~Self.contested)
        if owner == me { return .takenTwice }
        if !Exec(world).lend(me, to: owner, for: number, &spinning) { return .closed(owner: owner) }
        // Relaxed: the releaser reads them under the lending lock.
        world[me].reason.store(reason, .relaxed)
        world[me].state.store(ThreadState.waiting.rawValue, .relaxed)
        // No bit: nothing ends this wait early, which the proof of lending needs.
        world[me].wait.store(WaitState.waiting(endsFor: 0), .sequentiallyConsistent)
        return .queued
    }

    /// By the owner.
    public func release(_ world: W, _ number: UInt64, _ context: inout Sleepable) {
        let me = world.currentThread()
        // Releasing: pairs with whoever takes the lock next without the lending lock.
        if word.compareExchange(me.rawValue, 0, .releasing) { return }
        world.withLock(world.lending.lock, &context) { spinning in handOff(world, number, me, &spinning) }
    }

    /// The step of `release` for a contested lock, under the lending lock.
    public func handOff(_ world: W, _ number: UInt64, _ me: ThreadRef, _ spinning: inout Spinning) {
        precondition(word.load(.relaxed) == me.rawValue | Self.contested, "a sleep lock is released by another thread")
        let (next, hasOthers) = Exec(world).handOver(number, from: me, &spinning)
        // Relaxed: the new owner sleeps, and sees this and what the old one wrote through the
        // lock of the run queue that `makeReady` takes.
        word.store(next.rawValue | (hasOthers ? Self.contested : 0), .relaxed)
        // Relaxed: nobody else wakes it, and it set this under the lending lock.
        let isWoken = Exec(world).endWait(next, world[next].wait.load(.relaxed), as: .woken)
        precondition(isWoken)
        // Last: it may run at once, and finds its priority and the word as they are to be.
        Exec(world).makeReady(next, &spinning)
    }
}

#if hasFeature(Embedded)
/// A lock that owns the value it guards, and whose waiters sleep. While they wait they lend
/// their priority to the owner. It is not recursive.
public struct SleepLock<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let word: SleepLockWord<KernelWorld>
    private let cell: Cell<Value>
    private let order: SleepOrder?

    /// Without an `order` it is held alone: nothing with one is waited for meanwhile.
    public init(_ value: consuming Value, reason: StaticString = "lock", order: SleepOrder? = nil) {
        self.order = order
        word = SleepLockWord(KernelWorld(), reason: reason)
        cell = Cell(value)
    }

    public borrowing func withLock<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout Value, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        // The address: the lock holds an atomic, so a borrow of it is not a copy, and it
        // stays while anyone borrows the lock.
        let number = withUnsafePointer(to: self) { UInt64(UInt(bitPattern: $0)) }
        willTake(order, number)
        word.take(KernelWorld(), number, &context, report: reportWaiting)
        defer {
            word.release(KernelWorld(), number, &context)
            hasReleased(order, number)
        }
        // Sound: the lock is held, so this is the only access.
        return try unsafe cell.withValue { (value) throws(E) -> R in try body(&value, &context) }
    }
}

/// One line of the chain that a panic is about.
func reportWaiting(_ waiter: ThreadRef, _ lock: UInt64, _ owner: ThreadRef) {
    let world = KernelWorld()
    // Sound: every thread of the chain waits for a lock or holds one, under the lending lock.
    let first = unsafe world.thread(waiter), second = unsafe world.thread(owner)
    // Sound: the same.
    let waiting = unsafe first.pointee.name, holding = unsafe second.pointee.name
    // Sound: the same.
    log("  thread \(unsafe first.pointee.id) \(waiting.bytes.span.extracting(first: length(of: waiting)))")
    log("    waits for the lock at \(hex: lock)")
    // Sound: the same.
    log("    which thread \(unsafe second.pointee.id) \(holding.bytes.span.extracting(first: length(of: holding))) holds")
}

/// Up to the zero that ends it.
private func length(of name: ThreadName) -> Int {
    var count = 0
    while count < 20, name.bytes[count] != 0 { count += 1 }
    return count
}
#endif
