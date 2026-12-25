// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// A scheduler's policy: which of the ready threads of one CPU runs next. It knows a thread
/// only as its words in the world, which hold the links, so nothing here is `mutating`.
/// Whoever calls it holds the queue's lock (docs/lld/threads.md, The scheduler).
public protocol SchedulerPolicy: ~Copyable {
    associatedtype Threads: ExecWorld
    func insert(_ world: Threads, _ thread: ThreadRef, priority: UInt64, first: Bool)
    func takeBest(_ world: Threads) -> ThreadRef?
    /// Only one that may move.
    func takeForOther(_ world: Threads) -> ThreadRef?
    /// `priority` is the one that it was inserted under.
    func remove(_ world: Threads, _ thread: ThreadRef, priority: UInt64)
    /// To the end of the list of another priority. Nobody may see the queue without it.
    func move(_ world: Threads, _ thread: ThreadRef, from old: UInt64, to new: UInt64)
    func shouldPreempt(running: UInt64, by new: UInt64) -> Bool
    /// Nil: nobody waits for this CPU at that priority.
    func slice(_ world: Threads, running: UInt64) -> UInt64?
}

/// The threads that are ready to run on one CPU: 64 lists, each of four priorities, as
/// stock's, and first come first served within one.
public struct RunQueue<W: ExecWorld>: ~Copyable, SchedulerPolicy {
    /// Guards the queue, the run-queue words of every thread in it, and the two below.
    public let lock: W.Lock
    /// The priority of what runs here, or `idlePriority`.
    public let runningPriority: W.Plain
    /// When the running thread's time is over. All ones: no end.
    public let sliceEnd: W.Plain
    /// How many are in it. Written under the lock, and read also without.
    public let count: W.Word
    /// A thread's time, in the counter's units. Set before the CPU is used.
    public let sliceLength: W.Plain
    /// 1 while the thread that this CPU has just left has ended. Only the CPU itself uses
    /// it, between the two sides of a switch, with interrupts masked.
    public let leftIsDead: W.Plain

    /// Bit n: list n is not empty.
    private let occupied: W.Plain
    private let heads: InlineArray<64, W.Plain>
    private let tails: InlineArray<64, W.Plain>

    /// Later than any thread's.
    public static var idlePriority: UInt64 { 256 }

    public init(_ world: W) {
        lock = world.makeLock("run queue", .runQueue)
        runningPriority = world.makePlain("running priority", Self.idlePriority)
        sliceEnd = world.makePlain("slice end", .max)
        count = world.makeWord("queue count", 0)
        sliceLength = world.makePlain("slice length", 100)
        leftIsDead = world.makePlain("left is dead", 0)
        occupied = world.makePlain("occupied lists", 0)
        heads = InlineArray { _ in world.makePlain("list head", 0) }
        tails = InlineArray { _ in world.makePlain("list tail", 0) }
    }

    private static func list(_ priority: UInt64) -> Int { Int(truncatingIfNeeded: priority >> 2) }

    public func insert(_ world: W, _ thread: ThreadRef, priority: UInt64, first: Bool) {
        link(world, thread, priority: priority, first: first)
        // Sequentially consistent: see `finishSwitch`.
        count.store(count.load(.relaxed) &+ 1, .sequentiallyConsistent)
    }

    public func remove(_ world: W, _ thread: ThreadRef, priority: UInt64) {
        unlink(world, thread, priority: priority)
        count.store(count.load(.relaxed) &- 1, .sequentiallyConsistent)
    }

    /// The count is not touched: an idle CPU reads it without the lock, and one that found 0
    /// would wait for an interrupt that nobody sends.
    public func move(_ world: W, _ thread: ThreadRef, from old: UInt64, to new: UInt64) {
        unlink(world, thread, priority: old)
        link(world, thread, priority: new, first: false)
    }

    private func link(_ world: W, _ thread: ThreadRef, priority: UInt64, first: Bool) {
        let list = Self.list(priority)
        let next = first ? heads[list].load() : 0
        let previous = first ? 0 : tails[list].load()
        world[thread].runNext.store(next)
        world[thread].runPrevious.store(previous)
        if previous == 0 { heads[list].store(thread.rawValue) } else { world[ThreadRef(previous)].runNext.store(thread.rawValue) }
        if next == 0 { tails[list].store(thread.rawValue) } else { world[ThreadRef(next)].runPrevious.store(thread.rawValue) }
        occupied.store(occupied.load() | 1 << UInt64(list))
    }

    private func unlink(_ world: W, _ thread: ThreadRef, priority: UInt64) {
        let list = Self.list(priority)
        let next = world[thread].runNext.load(), previous = world[thread].runPrevious.load()
        if previous == 0 {
            precondition(heads[list].load() == thread.rawValue, "not in the list of its priority")
            heads[list].store(next)
        } else {
            world[ThreadRef(previous)].runNext.store(next)
        }
        if next == 0 { tails[list].store(previous) } else { world[ThreadRef(next)].runPrevious.store(previous) }
        world[thread].runNext.store(0)
        world[thread].runPrevious.store(0)
        if heads[list].load() == 0 { occupied.store(occupied.load() & ~(1 << UInt64(list))) }
    }

    /// The first thread, from the best list on, that `accept` takes. It is removed.
    private func take(_ world: W, _ accept: (ThreadRef) -> Bool) -> ThreadRef? {
        var lists = occupied.load()
        while lists != 0 {
            let list = lists.trailingZeroBitCount
            lists &= lists &- 1
            var at = heads[list].load()
            while at != 0 {
                let thread = ThreadRef(at)
                if accept(thread) {
                    remove(world, thread, priority: world[thread].queuedPriority.load())
                    return thread
                }
                at = world[thread].runNext.load()
            }
        }
        return nil
    }

    public func takeBest(_ world: W) -> ThreadRef? { take(world) { _ in true } }

    public func takeForOther(_ world: W) -> ThreadRef? {
        // Acquiring: pairs with `finishSwitch`, which releases the thread's saved stack.
        take(world) { world[$0].onCpu.load(.acquiring) == CpuField.none && world[$0].boundTo.load(.relaxed) == CpuField.none }
    }

    /// The one at place `index`, counted from the best. For random preemption.
    public func takeAt(_ world: W, _ index: Int) -> ThreadRef? {
        var left = index
        return take(world) { _ in
            left -= 1
            return left < 0
        }
    }

    /// The first priority of the best list that has a thread.
    public func bestPriority() -> UInt64? {
        let lists = occupied.load()
        return lists == 0 ? nil : UInt64(lists.trailingZeroBitCount) << 2
    }

    public func shouldPreempt(running: UInt64, by new: UInt64) -> Bool { new >> 2 < running >> 2 }

    public func slice(_ world: W, running: UInt64) -> UInt64? {
        let lists = occupied.load()
        if lists == 0 || UInt64(lists.trailingZeroBitCount) > running >> 2 { return nil }
        return sliceLength.load()
    }
}
