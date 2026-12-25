// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The two gates of a mount (docs/lld/vnode-layer.md, Mounts): the write section, and the way
// through the root. Their words are the world's, so that the model checker runs them.

/// The write section. Its first class is every change, the second what others wait for: the
/// last use of a file and writing back.
struct WriteGate<W: ExecWorld>: Waitable, ~Copyable {
    let waiters: WaitQueue<W>
    /// 0: open. 1: closed to the first class. 2: to both.
    let closed: W.Plain
    let first: W.Plain
    let second: W.Plain
    /// The thread that suspended it, which is let in.
    let owner: W.Plain
    /// Changes are refused with `EROFS`.
    let readOnly: W.Plain

    init(_ world: W) {
        waiters = WaitQueue(world)
        closed = world.makePlain("gate closed", 0)
        first = world.makePlain("first class", 0)
        second = world.makePlain("second class", 0)
        owner = world.makePlain("gate owner", 0)
        readOnly = world.makePlain("read only", 0)
    }
}

/// Who is on the way through a mount's root, so that unmounting can wait for them.
struct Crossings<W: ExecWorld>: Waitable, ~Copyable {
    let waiters: WaitQueue<W>
    /// 0: open. 1: closed while somebody unmounts. 2: the mount is gone.
    let state: W.Plain
    let inside: W.Plain

    init(_ world: W) {
        waiters = WaitQueue(world)
        state = world.makePlain("crossings state", 0)
        inside = world.makePlain("crossings inside", 0)
    }
}

/// Runs `body` under the lock, without waiting.
func underLock<L: WaitLock & ~Copyable, R: ~Copyable>(
    _ lock: borrowing L, _ context: inout Sleepable, _ body: (inout L.Value, inout Spinning) -> R
) -> R {
    var result: R? = nil
    _ = lock.locked(&context, next: { _, _ in }) { value, spinning in
        result = body(&value, &spinning)
        return false
    }
    return result.take()!
}

/// Sleeps until `body` returns a value. Nothing else ends the wait.
func waitUnder<L: WaitLock & ~Copyable, R: ~Copyable>(
    _ lock: borrowing L, _ world: L.Value.Threads, _ context: inout Sleepable, _ reason: StaticString,
    _ body: (inout L.Value, inout Spinning) -> R?
) -> R where L.Value: Waitable & ~Copyable {
    do throws(Errno) {
        return try Exec(world).wait(lock, &context, reason: waitReason(reason), deadline: nil, body)
    } catch {
        panic("a wait without a deadline has timed out")
    }
}

extension LifeWorld where Self: ~Copyable {
    /// Every change enters before it locks a vnode. The wait ends only for the thread's end.
    borrowing func enterFirst(_ context: inout Sleepable) throws(Errno) {
        let world = threads
        let me = world.currentThread().rawValue
        let isIn: Bool = withGate { lock in
            do throws(WaitEnd) {
                return try Exec(world).wait(
                    lock, &context, reason: waitReason("writes"), deadline: nil, endsFor: .end
                ) { gate, _ -> Bool? in
                    if gate.closed.load() != 0 && gate.owner.load() != me { return nil }
                    gate.first.store(gate.first.load() + 1)
                    return true
                }
            } catch {
                return false
            }
        }
        if !isIn { throw .EINTR }
    }

    borrowing func leaveFirst(_ context: inout Sleepable) {
        let world = threads
        withGate { lock in
            underLock(lock, &context) { gate, spinning in
                gate.first.store(gate.first.load() - 1)
                if gate.first.load() == 0 { gate.waiters.wakeAll(world, &spinning) }
            }
        }
    }

    /// Never waits: for who has a vnode locked, or must not wait.
    borrowing func kernelTryEnterSecond(_ context: inout Sleepable) -> Bool {
        let me = threads.currentThread().rawValue
        return withGate { lock in
            underLock(lock, &context) { gate, _ in
                if gate.closed.load() >= 2 && gate.owner.load() != me { return false }
                gate.second.store(gate.second.load() + 1)
                return true
            }
        }
    }

    /// For who holds no vnode. It is also open to whoever is inside the first class, since
    /// it closes only when that is empty.
    borrowing func kernelEnterSecond(_ context: inout Sleepable) {
        let world = threads
        let me = world.currentThread().rawValue
        withGate { lock in
            waitUnder(lock, world, &context, "writes") { gate, _ -> Void? in
                if gate.closed.load() >= 2 && gate.owner.load() != me { return nil }
                gate.second.store(gate.second.load() + 1)
                return ()
            }
        }
    }

    borrowing func kernelLeaveSecond(_ context: inout Sleepable) {
        let world = threads
        withGate { lock in
            underLock(lock, &context) { gate, spinning in
                gate.second.store(gate.second.load() - 1)
                if gate.second.load() == 0 { gate.waiters.wakeAll(world, &spinning) }
            }
        }
    }

    /// Closes it to the first class and waits until that is empty, then the same for the
    /// second. The caller becomes the owner. It holds no vnode.
    borrowing func suspendWrites(_ context: inout Sleepable) {
        let world = threads
        let me = world.currentThread().rawValue
        withGate { lock in
            waitUnder(lock, world, &context, "suspend") { gate, _ -> Void? in
                if gate.closed.load() != 0 { return nil }
                gate.closed.store(1)
                gate.owner.store(me)
                return ()
            }
            waitUnder(lock, world, &context, "suspend") { gate, _ -> Void? in
                if gate.first.load() != 0 { return nil }
                gate.closed.store(2)
                return ()
            }
            waitUnder(lock, world, &context, "suspend") { gate, _ -> Void? in
                gate.second.load() == 0 ? () : nil
            }
        }
    }

    borrowing func resumeWrites(_ context: inout Sleepable) {
        let world = threads
        withGate { lock in
            underLock(lock, &context) { gate, spinning in
                precondition(gate.owner.load() == world.currentThread().rawValue, "resumed by another than suspended")
                gate.closed.store(0)
                gate.owner.store(0)
                gate.waiters.wakeAll(world, &spinning)
            }
        }
    }

    borrowing func setReadOnly(_ isReadOnly: Bool, _ context: inout Sleepable) {
        withGate { lock in
            underLock(lock, &context) { gate, _ in gate.readOnly.store(isReadOnly ? 1 : 0) }
        }
    }

    borrowing func isReadOnly(_ context: inout Sleepable) -> Bool {
        withGate { lock in underLock(lock, &context) { gate, _ in gate.readOnly.load() != 0 } }
    }

    // MARK: Crossings

    /// Before the root is asked for, with no vnode locked and outside the write section.
    /// False: the mount is gone, and the caller looks again at what covers the directory.
    borrowing func enterCrossing(_ context: inout Sleepable) -> Bool {
        let world = threads
        return withCrossings { lock in
            waitUnder(lock, world, &context, "crossing") { gate, _ -> Bool? in
                switch gate.state.load() {
                case 0:
                    gate.inside.store(gate.inside.load() + 1)
                    return true
                case 1: return nil
                default: return false
                }
            }
        }
    }

    borrowing func leaveCrossing(_ context: inout Sleepable) {
        let world = threads
        withCrossings { lock in
            underLock(lock, &context) { gate, spinning in
                gate.inside.store(gate.inside.load() - 1)
                if gate.inside.load() == 0 { gate.waiters.wakeAll(world, &spinning) }
            }
        }
    }

    /// Returns when nobody is on the way through.
    borrowing func closeCrossings(_ context: inout Sleepable) {
        let world = threads
        withCrossings { lock in
            underLock(lock, &context) { gate, _ in gate.state.store(1) }
            waitUnder(lock, world, &context, "crossing") { gate, _ -> Void? in
                gate.inside.load() == 0 ? () : nil
            }
        }
    }

    /// Opens them again, or for good: those that wait go on either way.
    borrowing func openCrossings(isGone: Bool, _ context: inout Sleepable) {
        let world = threads
        withCrossings { lock in
            underLock(lock, &context) { gate, spinning in
                gate.state.store(isGone ? 2 : 0)
                gate.waiters.wakeAll(world, &spinning)
            }
        }
    }
}
