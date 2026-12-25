// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Sleeping and waking (docs/lld/threads.md). A wait list is plain data inside the value that
// a spin lock guards, so whoever can reach it holds that lock.

/// The threads that sleep until something is done with the value the list is in.
public struct WaitQueue<W: ExecWorld>: ~Copyable {
    private let first: W.Plain
    private let last: W.Plain

    public init(_ world: W) {
        first = world.makePlain("first waiter", 0)
        last = world.makePlain("last waiter", 0)
    }

    public var isEmpty: Bool { first.load() == 0 }

    func append(_ world: W, _ thread: ThreadRef) {
        precondition(world[thread].isListed.load() == 0)
        let previous = last.load()
        world[thread].waitNext.store(0)
        world[thread].waitPrevious.store(previous)
        if previous == 0 { first.store(thread.rawValue) } else { world[ThreadRef(previous)].waitNext.store(thread.rawValue) }
        last.store(thread.rawValue)
        world[thread].isListed.store(1)
    }

    func remove(_ world: W, _ thread: ThreadRef) {
        let next = world[thread].waitNext.load(), previous = world[thread].waitPrevious.load()
        if previous == 0 { first.store(next) } else { world[ThreadRef(previous)].waitNext.store(next) }
        if next == 0 { last.store(previous) } else { world[ThreadRef(next)].waitPrevious.store(previous) }
        world[thread].isListed.store(0)
    }

    /// The one with the best priority, the oldest among equals.
    private func best(_ world: W) -> ThreadRef? {
        var at = first.load()
        var best: ThreadRef? = nil
        var priority = UInt64.max
        while at != 0 {
            let thread = ThreadRef(at)
            let its = world[thread].priority.load(.relaxed)
            if its < priority { (best, priority) = (thread, its) }
            at = world[thread].waitNext.load()
        }
        return best
    }

    /// Wakes `thread`, unless its wait has ended: a timeout or a poster was first. It is off
    /// the list either way.
    private func wake(_ world: W, _ thread: ThreadRef, _ context: inout Spinning) -> Bool {
        remove(world, thread)
        // Relaxed: the thread stored the word under the object's lock, which is held.
        if !Exec(world).endWait(thread, world[thread].wait.load(.relaxed), as: .woken) { return false }
        Exec(world).makeReady(thread, &context)
        return true
    }

    /// True if one was woken.
    @discardableResult
    public func wakeOne(_ world: W, _ context: inout Spinning) -> Bool {
        while let thread = best(world) {
            if wake(world, thread, &context) { return true }
        }
        return false
    }

    public func wakeAll(_ world: W, _ context: inout Spinning) {
        while first.load() != 0 { _ = wake(world, ThreadRef(first.load()), &context) }
    }
}

/// A value with a wait list, which a lock guards.
public protocol Waitable: ~Copyable {
    associatedtype Threads: ExecWorld
    var waiters: WaitQueue<Threads> { borrow }
}

/// Up to 8 characters in a word, the first in the low byte.
public func waitReason(_ text: StaticString) -> UInt64 {
    var word: UInt64 = 0
    for index in 0..<min(text.utf8CodeUnitCount, 8) {
        // Sound: a StaticString's pointer is to that many bytes.
        word |= UInt64(unsafe text.utf8Start[index]) << UInt64(8 * index)
    }
    return word
}

/// A lock around a value, as far as `wait` needs it. A protocol, since a
/// closure that holds the caller's `body` cannot be given to another function parameter.
public protocol WaitLock: ~Copyable {
    associatedtype Value: ~Copyable
    /// Runs `body` under the lock, and then `next` with the lock released and interrupts
    /// still masked, as `SpinLock.withLock(_:thenMasked:_:)` does.
    borrowing func locked(
        _ context: inout Sleepable, next: (borrowing Bool, inout Masked) -> Void,
        _ body: (inout Value, inout Spinning) -> Bool) -> Bool
}

extension Exec {
    /// Sleeps until `body` returns a value. `ETIMEDOUT` when it has none and `deadline`, a
    /// value of the counter, has passed.
    public func wait<L: WaitLock & ~Copyable, R: ~Copyable>(
        _ lock: borrowing L, _ context: inout Sleepable, reason: UInt64, deadline: UInt64?,
        _ body: (inout L.Value, inout Spinning) -> R?
    ) throws(Errno) -> R where L.Value: Waitable, L.Value.Threads == W {
        try wait(lock, list: { value, use in use(value.waiters) }, &context, reason: reason, deadline: deadline, body)
    }

    /// The same, which what `endsFor` names may end as well: then `lookAtAttention` says
    /// whether the wait goes on, with the same deadline. No lock is held for that, so `body`
    /// is asked again afterwards. With `.signals` the caller holds no lock that sleeps.
    public func wait<L: WaitLock & ~Copyable, R: ~Copyable>(
        _ lock: borrowing L, _ context: inout Sleepable, reason: UInt64, deadline: UInt64?, endsFor: EndsFor,
        _ body: (inout L.Value, inout Spinning) -> R?
    ) throws(WaitEnd) -> R where L.Value: Waitable, L.Value.Threads == W {
        try wait(lock, list: { value, use in use(value.waiters) }, &context, reason: reason, deadline: deadline,
                 endsFor: endsFor, body)
    }

    /// The first form, with any list that `lock` guards: `list` lends it.
    func wait<L: WaitLock & ~Copyable, R: ~Copyable>(
        _ lock: borrowing L, list: (borrowing L.Value, (borrowing WaitQueue<W>) -> Void) -> Void,
        _ context: inout Sleepable, reason: UInt64, deadline: UInt64?,
        _ body: (inout L.Value, inout Spinning) -> R?
    ) throws(Errno) -> R {
        do throws(WaitEnd) {
            return try wait(lock, list: list, &context, reason: reason, deadline: deadline, endsFor: .never, body)
        } catch {
            // Nothing but the time ends such a wait.
            throw .ETIMEDOUT
        }
    }

    /// The second form, with any list that `lock` guards: for a value with more than one, such
    /// as a pipe's readers and writers.
    public func wait<L: WaitLock & ~Copyable, R: ~Copyable>(
        _ lock: borrowing L, list: (borrowing L.Value, (borrowing WaitQueue<W>) -> Void) -> Void,
        _ context: inout Sleepable, reason: UInt64, deadline: UInt64?, endsFor: EndsFor,
        _ body: (inout L.Value, inout Spinning) -> R?
    ) throws(WaitEnd) -> R {
        // Else a stopped process would keep others out.
        precondition(endsFor != .signals || !world.holdsSleepLocks(), "a wait for signals holds a lock that sleeps")
        let mask = endsFor == .never || !world.hasProgram() ? 0 : endsFor.bits
        var result: R? = nil
        var isTimedOut = false
        // It was interrupted, or did not go to sleep for its attention.
        var mustLook = false
        while true {
            let sleeps = lock.locked(&context, next: { sleeps, masked in
                // Also when it was woken meanwhile: it is then in this CPU's queue.
                if copy sleeps { reschedule(.block, &masked) }
            }) { value, spinning in
                let current = world.currentThread()
                // A waker takes the thread off the list; a timer and a poster do not.
                if (isTimedOut || mustLook) && world[current].isListed.load() != 0 {
                    list(value) { $0.remove(world, current) }
                }
                // Relaxed: nobody ends a wait that is not *waiting*.
                world[current].wait.store(WaitState.none.rawValue, .relaxed)
                result = body(&value, &spinning)
                if result != nil || mustLook { return false }
                if let deadline, isTimedOut || world.now() >= deadline {
                    isTimedOut = true
                    return false
                }
                precondition(current != .none, "a wait before there are threads")
                precondition(current.rawValue != world[cpu: world.cpu(&spinning)].idleThread.load(.relaxed),
                             "the idle thread cannot sleep")
                world[current].reason.store(reason, .relaxed)
                // Before the word: a poster may make the thread ready as soon as it sees it.
                world[current].state.store(ThreadState.waiting.rawValue, .relaxed)
                let word = WaitState.waiting(endsFor: mask)
                // This store and load, and those of `post`, are sequentially consistent:
                // either the poster sees the wait, or this sees the bit.
                world[current].wait.store(word, .sequentiallyConsistent)
                if mask != 0 && world[current].attention.load(.sequentiallyConsistent) & mask != 0
                    // Relaxed: it only decides who has ended the wait. If a poster has, the
                    // thread goes to sleep like any other, and is made ready.
                    && world[current].wait.compareExchange(word, WaitState.none.rawValue, .relaxed) {
                    world[current].state.store(ThreadState.running.rawValue, .relaxed)
                    mustLook = true
                    return false
                }
                list(value) { $0.append(world, current) }
                if let deadline { armOwnTimer(at: deadline, &spinning) }
                return true
            }
            if sleeps {
                // Relaxed: who ended the wait wrote this before the run queue's lock.
                let state = world[world.currentThread()].wait.load(.relaxed)
                isTimedOut = state == WaitState.timedOut.rawValue
                mustLook = state == WaitState.interrupted.rawValue
                // Once a wait has ended, no heap has the thread.
                if deadline != nil && !isTimedOut { removeOwnTimer(&context) }
                continue
            }
            if result != nil || !mustLook { break }
            mustLook = false
            if case .interrupted(let restart) = world.lookAtAttention(&context) {
                throw .interrupted(restart: restart)
            }
        }
        guard let result = result.take() else { throw .timedOut }
        return result
    }
}

// MARK: The kernel's form

extension SpinLock: WaitLock where Value: ~Copyable {
    public borrowing func locked(
        _ context: inout Sleepable, next: (borrowing Bool, inout Masked) -> Void,
        _ body: (inout Value, inout Spinning) -> Bool
    ) -> Bool {
        withLock(&context, thenMasked: next, body)
    }
}

#if hasFeature(Embedded)
extension SpinLock where Value: Waitable & ~Copyable, Value.Threads == KernelWorld {
    /// Sleeps until `body` returns a value, which it is asked for under the lock: first now,
    /// and then after each wake-up.
    public borrowing func wait<R: ~Copyable>(
        _ context: inout Sleepable, reason: StaticString, deadline: UInt64?,
        _ body: (inout Value, inout Spinning) -> R?
    ) throws(Errno) -> R {
        try Exec(KernelWorld()).wait(self, &context, reason: waitReason(reason), deadline: deadline, body)
    }

    /// The same, which what `endsFor` names may end as well. A thread without a program has
    /// no attention, and waits as with `.never`.
    public borrowing func wait<R: ~Copyable>(
        _ context: inout Sleepable, reason: StaticString, deadline: UInt64?, endsFor: EndsFor,
        _ body: (inout Value, inout Spinning) -> R?
    ) throws(WaitEnd) -> R {
        try Exec(KernelWorld()).wait(
            self, &context, reason: waitReason(reason), deadline: deadline, endsFor: endsFor, body)
    }
}

extension SpinLock where Value: ~Copyable {
    /// The same on a list that is not in the value, such as the one that each process has
    /// under the tree's lock. `list` stays where it is meanwhile, since the caller lends it.
    public borrowing func wait<R: ~Copyable>(
        on list: borrowing GuardedWaitList<Value>, _ context: inout Sleepable, reason: StaticString, deadline: UInt64?,
        _ body: (inout Value, inout Spinning) -> R?
    ) throws(Errno) -> R {
        try Exec(KernelWorld()).wait(
            self, list: { _, use in use(list.threads) }, &context, reason: waitReason(reason), deadline: deadline, body)
    }

    public borrowing func wait<R: ~Copyable>(
        on list: borrowing GuardedWaitList<Value>, _ context: inout Sleepable, reason: StaticString, deadline: UInt64?,
        endsFor: EndsFor, _ body: (inout Value, inout Spinning) -> R?
    ) throws(WaitEnd) -> R {
        try Exec(KernelWorld()).wait(
            self, list: { _, use in use(list.threads) }, &context, reason: waitReason(reason), deadline: deadline,
            endsFor: endsFor, body)
    }
}

/// The kernel's wait list: a field of a value that a `SpinLock` guards.
public typealias WaitList = WaitQueue<KernelWorld>

/// A wait list outside of the value whose lock guards it. It is reached only with that value,
/// which only the lock lends. Where many locks guard values of one type, whoever has the list
/// sees to it that it is the right one's: the list and the lock are fields of one object.
public struct GuardedWaitList<Value: ~Copyable>: ~Copyable {
    fileprivate let threads = WaitList()
    public init() {}

    public borrowing func isEmpty(_ value: borrowing Value) -> Bool { threads.isEmpty }
    /// True if one was woken.
    @discardableResult
    public borrowing func wakeOne(_ value: inout Value, _ context: inout Spinning) -> Bool { threads.wakeOne(&context) }
    public borrowing func wakeAll(_ value: inout Value, _ context: inout Spinning) { threads.wakeAll(&context) }
}

extension WaitQueue where W == KernelWorld {
    public init() { self.init(KernelWorld()) }
    @discardableResult
    public func wakeOne(_ context: inout Spinning) -> Bool { wakeOne(KernelWorld(), &context) }
    public func wakeAll(_ context: inout Spinning) { wakeAll(KernelWorld(), &context) }
}
#endif
