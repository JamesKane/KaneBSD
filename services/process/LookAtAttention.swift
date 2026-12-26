// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// What a wait's early end means (docs/lld/syscall-path.md, Waiting, signals and restarts).

private enum Found {
    case look(Look)
    /// It is marked as stopped, and stops here.
    case stop
}

extension ThreadHost where Self: ~Copyable {
    /// The running thread was asked for in a wait. It holds no lock that sleeps, unless the
    /// wait was one that only its end ends.
    public borrowing func lookAtAttention(_ context: inout Sleepable) -> Look {
        while true {
            // Its end needs no look, and ends the wait to stop here too.
            if ownAttention().contains(.end) {
                locked(&context) { target, name, _ in
                    if target.gathering(byOtherThan: name) == .boundary { setOwnAttention(.stop) }
                }
                return .interrupted(restart: true)
            }
            switch look(&context) {
            case .look(let look): return look
            case .stop:
                // Whichever way it comes back, the table is gone through from its top.
                _ = stopInWait(&context)
            }
        }
    }

    /// The table, under one hold of the locks, down to where it stops here.
    @inline(never) private borrowing func look(_ context: inout Sleepable) -> Found {
        lockedWithTree(&context) { outside, target, name, spinning in
            if let kind = target.gathering(byOtherThan: name), kind == .boundary {
                // Only the bit makes it park, and it may have been cleared.
                setOwnAttention(.stop)
                return .look(.interrupted(restart: true))
            }
            if let gathering = target.gathering, gathering.kind == .end {
                // Another's: *end* is set. Its own: the process ends, and takes no signals.
                if target.gathering(byOtherThan: name) != nil { return .look(.interrupted(restart: true)) }
                clearOwnAttention(.signal | .stop | .traced)
                return .look(.waitAgain)
            }
            if ownAttention().contains(.signal) {
                let next = target.peekSignal(for: name, outside)
                if next.signal != nil && next.taking == .stop {
                    _ = target.takeSignal(for: name, outside, &spinning)
                }
            }
            if ownAttention() & (.stop | .traced) != .none {
                clearOwnAttention(.stop | .traced)
                if target.isStopped {
                    target.storeStopped(true, of: name)
                    return .stop
                }
            }
            if ownAttention().contains(.signal) {
                let next = target.peekSignal(for: name, outside)
                if let signal = next.signal {
                    // The bit stays, for the boundary.
                    return .look(.interrupted(restart: target.action(of: signal).flags.contains(.restart)))
                }
                clearOwnAttention(.signal)
                // Held by `sigfastblock` alone: the way back tells the word of it.
                let its = target.standing(of: name)
                let held = (target.pending(of: name) | target.pending(of: nil)) & its.alsoBlocked
                if !held.subtracting(its.mask).isEmpty { setOwnAttention(.mask) }
            }
            return .look(.waitAgain)
        }
    }
}
