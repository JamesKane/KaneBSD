// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// Parking and stopping (docs/lld/process-lifecycle.md, Gathering the threads and Signals).
// Whoever makes the count of those that are parked or stopped complete tells the parent.

extension ThreadHost where Self: ~Copyable {
    public borrowing func goOn(_ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning) {
        lookAfterStop(&target, name, &spinning)
    }

    /// The *signal* bit was cleared by a look that found nothing to act on in a stopped
    /// process. So it is set again for what is pending and not blocked.
    public borrowing func lookAfterStop(
        _ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning
    ) {
        target.lookAgain(name, &spinning)
    }

    public borrowing func stayParked(
        _ target: inout Target, _ name: Target.ListedThread, _ spinning: inout Spinning
    ) {}

    /// Whether a thread at the boundary stays there.
    borrowing func mustStay(_ target: inout Target, _ name: Target.ListedThread) -> Bool {
        if target.gathering(byOtherThan: name) != nil { return true }
        // A gatherer for the end does not stop in its gathering.
        if let gathering = target.gathering, gathering.kind == .end { return false }
        return target.isStopped
    }

    /// Marks the running thread as parked, passes on what was sent to it, takes a stop that
    /// nobody else would, and tells the parent if that made the count complete.
    @inline(never) public borrowing func park(_ context: inout Sleepable) {
        let isStopped = lockedWithTree(&context) { outside, target, name, spinning in
            _ = target.park(name, outside, &spinning)
            if target.gathering != nil { wake(.gathered, &target, &spinning) }
            return target.isStopped
        }
        if isStopped { tellOfStop(&context) }
    }

    /// Waits until no gathering and no stop holds the parked thread, and unparks it. False:
    /// its end came first, and it stays parked.
    @inline(never) public borrowing func unpark(_ context: inout Sleepable) -> Bool {
        sleep(on: .resumed, endsForEnd: true, &context) { target, name, spinning in
            if mustStay(&target, name) {
                stayParked(&target, name, &spinning)
                return false
            }
            target.storeParked(false, of: name)
            goOn(&target, name, &spinning)
            return true
        }
    }

    /// *Stop* at the boundary.
    @inline(never) borrowing func stopAtBoundary(_ context: inout Sleepable) {
        // Traced is for the debuggers of M4.
        clearOwnAttention(.stop | .traced)
        // A stop may be over before its thread gets here: `SIGCONT` came after the signal
        // step took it. Then too the thread looks again, as the look that took the stop
        // cleared its *signal* bit with other signals maybe pending.
        let mustPark = locked(&context) { target, name, spinning in
            if mustStay(&target, name) { return true }
            goOn(&target, name, &spinning)
            return false
        }
        if !mustPark { return }
        park(&context)
        _ = unpark(&context)
    }

    /// "Stop here", inside a wait, where the thread is marked as stopped already: until the
    /// process is not stopped any more, or another thread gathers. False: the thread ends.
    @inline(never) borrowing func stopInWait(_ context: inout Sleepable) -> Bool {
        tellOfStop(&context)
        let isWoken = sleep(on: .resumed, endsForEnd: true, &context) { target, name, spinning in
            if target.isStopped && target.gathering(byOtherThan: name) == nil { return false }
            target.storeStopped(false, of: name)
            goOn(&target, name, &spinning)
            return true
        }
        if !isWoken { locked(&context) { target, name, _ in target.storeStopped(false, of: name) } }
        return isWoken
    }
}
