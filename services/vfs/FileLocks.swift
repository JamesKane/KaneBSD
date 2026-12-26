// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Synchronization

// `flock` (docs/lld/vnode-layer.md, Open files): a lock of the whole file that an open file
// has, shared or alone. It goes with `LOCK_UN` or with the file's last use. What a file holds
// is changed only under its vnode's lock of these.

/// The `flock`s of one vnode.
struct AdvisoryLocks: Waitable, ~Copyable {
    var sharers = 0
    var isTaken = false
    let waiters = WaitList()
}

extension Use where Object == File {
    public var heldLock: FileLock { FileLock(rawValue: object.lockWord.load(ordering: .relaxed))! }

    /// `LOCK_UN` is `.none`. A file that holds the other kind lets it go first, as on stock,
    /// and may lose it that way. `EOPNOTSUPP` for what is on no vnode, `EWOULDBLOCK` with
    /// `doNotWait`, and a signal ends the wait.
    public borrowing func setLock(
        _ wanted: FileLock, doNotWait: Bool, _ context: inout Sleepable
    ) throws(Failure) {
        guard let found = vnodeUse() else { throw .errno(.EOPNOTSUPP) }
        var vnode: Use<Vnode>? = found
        var failure: Failure? = nil
        do throws(Failure) {
            switch vnode {
            case .some(let vnode): try lock(vnode, wanted, doNotWait: doNotWait, &context)
            case .none: break
            }
        } catch {
            failure = error
        }
        vnode.take()?.end(&context)
        if let failure { throw failure }
    }

    private borrowing func lock(
        _ vnode: borrowing Use<Vnode>, _ wanted: FileLock, doNotWait: Bool, _ context: inout Sleepable
    ) throws(Failure) {
        if heldLock == wanted { return }
        releaseLock(object, vnode, &context)
        if wanted == .none { return }
        do throws(WaitEnd) {
            let isDone: Bool = try vnode.object.advisory.wait(
                &context, reason: "flock", deadline: nil, endsFor: .signals
            ) { locks, _ -> Bool? in
                // Another thread may have locked the same file meanwhile.
                if FileLock(rawValue: object.lockWord.load(ordering: .relaxed)) == wanted { return true }
                let isFree = !locks.isTaken && (wanted == .shared || locks.sharers == 0)
                if !isFree { return doNotWait ? false : nil }
                if wanted == .shared { locks.sharers += 1 } else { locks.isTaken = true }
                object.lockWord.store(wanted.rawValue, ordering: .relaxed)
                return true
            }
            if !isDone { throw WaitEnd.timedOut }
        } catch {
            switch error {
            case .timedOut: throw .errno(.EWOULDBLOCK)
            case .interrupted(let restart): throw .interrupted(restart: restart)
            }
        }
    }
}

/// What `file` holds goes, and whoever waits looks again.
func releaseLock(_ file: borrowing File, _ vnode: borrowing Use<Vnode>, _ context: inout Sleepable) {
    vnode.object.advisory.withLock(&context) { locks, spinning in
        switch FileLock(rawValue: file.lockWord.load(ordering: .relaxed))! {
        case .none: return
        case .shared: locks.sharers -= 1
        case .exclusive: locks.isTaken = false
        }
        file.lockWord.store(FileLock.none.rawValue, ordering: .relaxed)
        locks.waiters.wakeAll(&spinning)
    }
}
