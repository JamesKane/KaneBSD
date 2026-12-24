// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Priority lending (docs/lld/threads.md, Locks that sleep). A thread that waits for a sleep
// lock lends its priority to the owner, and on along the chain of owners that wait themselves.
// A lock is known here by a number: in the kernel its address.
//
// One lock guards all of it: `blockedOn`, `lendsTo` and the lists of lenders of every thread,
// and every change of a priority. So the loads and stores here are relaxed: whoever wrote a
// word last held that lock.

/// The lock of every change of a priority, and of who waits for which lock that sleeps.
public struct Lending<W: ExecWorld>: ~Copyable {
    public let lock: W.Lock
    public init(_ world: W) { lock = world.makeLock("lending", .lending) }
}

// All of these under the lending lock.
extension Exec {
    /// `thread` waits for the lock that `owner` holds. False, and nothing is changed, when the
    /// chain of waiting would close: `owner` waits, along some way, for `thread`.
    public func lend(_ thread: ThreadRef, to owner: ThreadRef, for lock: UInt64, _ spinning: inout Spinning) -> Bool {
        var at = owner
        while at != .none {
            if at == thread { return false }
            at = ThreadRef(world[at].lendsTo.load())
        }
        world[thread].blockedOn.store(lock)
        world[thread].lendsTo.store(owner.rawValue)
        addLender(thread, to: owner)
        let lent = world[thread].priority.load(.relaxed)
        at = owner
        // An owner is never later than its lenders, so the first that is soon enough ends it.
        while at != .none, lent < world[at].priority.load(.relaxed) {
            setPriority(at, to: lent, &spinning)
            at = ThreadRef(world[at].lendsTo.load())
        }
        return true
    }

    /// `old` releases `lock`, which others wait for. The best of them, the oldest among equals,
    /// no longer waits, and the rest lend to it. The priorities of both are worked out again.
    /// `old` waits for nothing, so no chain goes on from it.
    public func handOver(_ lock: UInt64, from old: ThreadRef, _ spinning: inout Spinning)
        -> (next: ThreadRef, hasOthers: Bool)
    {
        // The list has the newest first, so of equals the last one met is the oldest.
        var best = ThreadRef.none, last = ThreadRef.none
        var bestPriority = UInt64.max
        var waiters = 0
        var at = ThreadRef(world[old].firstLender.load())
        while at != .none {
            if world[at].blockedOn.load() == lock {
                waiters += 1
                let priority = world[at].priority.load(.relaxed)
                if priority <= bestPriority { (best, bestPriority) = (at, priority) }
            }
            last = at
            at = ThreadRef(world[at].lenderNext.load())
        }
        precondition(best != .none, "a sleep lock is contested, and nobody waits for it")
        removeLender(best, from: old)
        world[best].blockedOn.store(0)
        world[best].lendsTo.store(0)
        // From the oldest to the newest, so that they keep their order in the new list.
        at = last == best ? ThreadRef(world[best].lenderPrevious.load()) : last
        while at != .none {
            let before = ThreadRef(world[at].lenderPrevious.load())
            if world[at].blockedOn.load() == lock {
                removeLender(at, from: old)
                addLender(at, to: best)
                world[at].lendsTo.store(best.rawValue)
            }
            at = before
        }
        world[best].lenderNext.store(0)
        world[best].lenderPrevious.store(0)
        // It comes out as it was, since `best` had the best priority of all that now lend to it.
        updatePriority(best, &spinning)
        updatePriority(old, &spinning)
        return (best, waiters > 1)
    }

    /// Calls `body` for each step of the chain that `thread` would close by waiting for `lock`,
    /// which `owner` holds: who waits, for which lock, and who holds that.
    public func closedChain(
        _ thread: ThreadRef, to owner: ThreadRef, for lock: UInt64,
        _ body: (_ waiter: ThreadRef, _ lock: UInt64, _ owner: ThreadRef) -> Void
    ) {
        body(thread, lock, owner)
        var at = owner
        while at != thread, at != .none {
            let next = ThreadRef(world[at].lendsTo.load())
            body(at, world[at].blockedOn.load(), next)
            at = next
        }
    }

    /// The best of its own and its lenders'.
    private func updatePriority(_ thread: ThreadRef, _ spinning: inout Spinning) {
        var priority = world[thread].basePriority.load(.relaxed)
        var at = ThreadRef(world[thread].firstLender.load())
        while at != .none {
            priority = min(priority, world[at].priority.load(.relaxed))
            at = ThreadRef(world[at].lenderNext.load())
        }
        if priority != world[thread].priority.load(.relaxed) { setPriority(thread, to: priority, &spinning) }
    }

    private func addLender(_ lender: ThreadRef, to owner: ThreadRef) {
        let first = ThreadRef(world[owner].firstLender.load())
        world[lender].lenderNext.store(first.rawValue)
        world[lender].lenderPrevious.store(0)
        if first != .none { world[first].lenderPrevious.store(lender.rawValue) }
        world[owner].firstLender.store(lender.rawValue)
    }

    /// Leaves `lender`'s own links as they were.
    private func removeLender(_ lender: ThreadRef, from owner: ThreadRef) {
        let next = ThreadRef(world[lender].lenderNext.load()), previous = ThreadRef(world[lender].lenderPrevious.load())
        if previous == .none {
            world[owner].firstLender.store(next.rawValue)
        } else {
            world[previous].lenderNext.store(next.rawValue)
        }
        if next != .none { world[next].lenderPrevious.store(previous.rawValue) }
    }
}
