// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The armed timers of one CPU: a pairing heap (Fredman, Sedgewick, Sleator and Tarjan, 1986)
// through links in the timers themselves, so it needs no memory of its own.

/// A timer, as an address in the kernel and an even number in the checker. That of a thread is
/// the thread's own number plus one, so whoever has it can tell.
public struct TimerRef: Equatable, Sendable {
    public let rawValue: UInt64
    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    public static var none: TimerRef { TimerRef(0) }
    @inline(__always) public init(of thread: ThreadRef) { rawValue = thread.rawValue | 1 }
    /// The thread that this timer is part of.
    @inline(__always) public var thread: ThreadRef? { rawValue & 1 == 1 ? ThreadRef(rawValue & ~1) : nil }
}

/// Guarded by the lock of the timers of the CPU whose heap it is in, or that is its home.
public struct TimerNode<W: ExecWorld>: ~Copyable {
    public let deadline: W.Plain
    /// 1 while it is in a heap.
    public let isArmed: W.Plain
    /// For whoever has the timer: what else it is doing.
    public let phase: W.Plain
    /// The CPU of its heap, plus one. A word, since it is read to find the lock.
    public let home: W.Word
    /// The first of those below it, the next beside it, and the one before it: the one beside
    /// it, or for a first one the one above.
    fileprivate let child: W.Plain
    fileprivate let next: W.Plain
    fileprivate let previous: W.Plain

    public init(_ world: W) {
        deadline = world.makePlain("deadline", 0)
        isArmed = world.makePlain("is armed", 0)
        phase = world.makePlain("phase", 0)
        home = world.makeWord("home", CpuField.none)
        child = world.makePlain("child", 0)
        next = world.makePlain("next", 0)
        previous = world.makePlain("previous", 0)
    }
}

public struct TimerHeap<W: ExecWorld>: ~Copyable {
    /// Guards the heap, and every node that is in it or has it as its home.
    public let lock: W.Lock
    private let root: W.Plain

    public init(_ world: W) {
        lock = world.makeLock("timers", .timers)
        root = world.makePlain("first timer", 0)
    }

    // All of these under the lock.

    /// The timer with the earliest deadline.
    public func first() -> TimerRef? {
        let first = TimerRef(root.load())
        return first == .none ? nil : first
    }

    public func firstDeadline(_ world: W) -> UInt64? { first().map { world[$0].deadline.load() } }

    /// A timer that is in no heap.
    public func insert(_ world: W, _ timer: TimerRef, at deadline: UInt64) {
        precondition(world[timer].isArmed.load() == 0)
        world[timer].deadline.store(deadline)
        world[timer].isArmed.store(1)
        world[timer].child.store(0)
        world[timer].next.store(0)
        world[timer].previous.store(0)
        root.store(join(world, TimerRef(root.load()), timer).rawValue)
    }

    /// A timer that is in this heap.
    public func remove(_ world: W, _ timer: TimerRef) {
        precondition(world[timer].isArmed.load() == 1)
        let below = pair(world, TimerRef(world[timer].child.load()))
        if TimerRef(root.load()) == timer {
            root.store(below.rawValue)
        } else {
            let next = TimerRef(world[timer].next.load()), previous = TimerRef(world[timer].previous.load())
            if TimerRef(world[previous].child.load()) == timer {
                world[previous].child.store(next.rawValue)
            } else {
                world[previous].next.store(next.rawValue)
            }
            if next != .none { world[next].previous.store(previous.rawValue) }
            root.store(join(world, TimerRef(root.load()), below).rawValue)
        }
        world[timer].isArmed.store(0)
        world[timer].child.store(0)
        world[timer].next.store(0)
        world[timer].previous.store(0)
    }

    /// Takes the first timer out, if its time has come.
    public func takeDue(_ world: W, now: UInt64) -> TimerRef? {
        guard let first = first(), world[first].deadline.load() <= now else { return nil }
        remove(world, first)
        return first
    }

    /// Two heaps into one. Neither has anything beside its root.
    private func join(_ world: W, _ one: TimerRef, _ other: TimerRef) -> TimerRef {
        if one == .none { return other }
        if other == .none { return one }
        let isFirst = world[one].deadline.load() <= world[other].deadline.load()
        let above = isFirst ? one : other, below = isFirst ? other : one
        let child = TimerRef(world[above].child.load())
        world[below].next.store(child.rawValue)
        world[below].previous.store(above.rawValue)
        if child != .none { world[child].previous.store(below.rawValue) }
        world[above].child.store(below.rawValue)
        return above
    }

    /// Joins a row of heaps: in pairs from the left, and the pairs from the right.
    private func pair(_ world: W, _ row: TimerRef) -> TimerRef {
        var rest = row
        /// The pairs, the last one first, through `next`.
        var pairs = TimerRef.none
        while rest != .none {
            let one = rest, other = TimerRef(world[one].next.load())
            rest = other == .none ? .none : TimerRef(world[other].next.load())
            detach(world, one)
            if other != .none { detach(world, other) }
            let joined = join(world, one, other)
            world[joined].next.store(pairs.rawValue)
            pairs = joined
        }
        var result = TimerRef.none
        while pairs != .none {
            let one = pairs
            pairs = TimerRef(world[one].next.load())
            detach(world, one)
            result = join(world, result, one)
        }
        return result
    }

    private func detach(_ world: W, _ timer: TimerRef) {
        world[timer].next.store(0)
        world[timer].previous.store(0)
    }
}
