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

    /// Wakes `thread`, unless a timeout was first. It is off the list either way.
    private func wake(_ world: W, _ thread: ThreadRef, _ context: inout Spinning) -> Bool {
        remove(world, thread)
        // Relaxed: what the waker wrote reaches the sleeper through the run queue's lock,
        // and, if it asks again, through the object's. Until `makeReady` it cannot run.
        if !world[thread].wait.compareExchange(WaitState.waiting.rawValue, WaitState.woken.rawValue, .relaxed) { return false }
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

    /// The same with any list that `lock` guards: `list` lends it.
    func wait<L: WaitLock & ~Copyable, R: ~Copyable>(
        _ lock: borrowing L, list: (borrowing L.Value, (borrowing WaitQueue<W>) -> Void) -> Void,
        _ context: inout Sleepable, reason: UInt64, deadline: UInt64?,
        _ body: (inout L.Value, inout Spinning) -> R?
    ) throws(Errno) -> R {
        var result: R? = nil
        var isTimedOut = false
        while true {
            let sleeps = lock.locked(&context, next: { sleeps, masked in
                // Also when it was woken meanwhile: it is then in this CPU's queue.
                if copy sleeps { reschedule(.block, &masked) }
            }) { value, spinning in
                let current = world.currentThread()
                // A thread that timed out may still be on the list.
                if isTimedOut && world[current].isListed.load() != 0 { list(value) { $0.remove(world, current) } }
                world[current].wait.store(WaitState.none.rawValue, .relaxed)
                result = body(&value, &spinning)
                if result != nil { return false }
                if let deadline, isTimedOut || world.now() >= deadline {
                    isTimedOut = true
                    return false
                }
                precondition(current != .none, "a wait before there are threads")
                precondition(current.rawValue != world[cpu: world.cpu(&spinning)].idleThread.load(.relaxed),
                             "the idle thread cannot sleep")
                world[current].reason.store(reason, .relaxed)
                world[current].wait.store(WaitState.waiting.rawValue, .relaxed)
                world[current].state.store(ThreadState.waiting.rawValue, .relaxed)
                list(value) { $0.append(world, current) }
                if let deadline { armOwnTimer(at: deadline, &spinning) }
                return true
            }
            if !sleeps { break }
            // Once a wait has ended, no heap has the thread, and a list only if it timed out.
            if deadline != nil {
                let state = world[world.currentThread()].wait.load(.relaxed)
                isTimedOut = state == WaitState.timedOut.rawValue
                if !isTimedOut { removeOwnTimer(&context) }
            }
        }
        guard let result = result.take() else { throw .ETIMEDOUT }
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
