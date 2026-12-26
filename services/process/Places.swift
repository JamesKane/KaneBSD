// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The places under `kern.maxproc` and `RLIMIT_NPROC` (docs/lld/process-lifecycle.md, Fork):
// a process has one until it is collected, so zombies count. Under the tree's lock.

/// The processes of one real user: stock's `ui_proccnt`. There as long as it has one.
struct UserPlaces: Counted, ~Copyable {
    struct Count: ~Copyable {
        var processes: UInt64 = 0
        var next: Ref<UserPlaces>? = nil
    }
    let references = RefCount()
    let user: UInt32
    let count = GuardedCell<Count, ProcessTree>(Count(), key: ProcessTree.key)
}

extension ProcessTree {
    /// Stock's `maxproc`, unless somebody has set another.
    public static var usualProcessLimit: Int { 6164 }

    /// The last places under `maxproc` are for the privileged.
    private static var keptPlaces: Int { 10 }

    /// A place for one more process under `maxproc`, before it is made. `EAGAIN`.
    mutating func takePlace(isPrivileged: Bool) throws(Errno) {
        let wanted = count + making + 1
        if wanted >= processLimit || (wanted >= processLimit - Self.keptPlaces && !isPrivileged) { throw .EAGAIN }
        making += 1
    }

    /// The child is linked into the tree, which counts it from here on, or is given up.
    mutating func placeSettled() { making -= 1 }

    /// The record of `user`, if it has a process.
    private mutating func places(of user: UInt32) -> Ref<UserPlaces>? {
        var at = users?.share()
        while let record = at {
            if record.object.user == user { return record }
            at = record.object.count.withValue(&self) { $0.next?.share() }
        }
        return nil
    }

    /// Counts one more process of `user`, up to `limit` without `isPrivileged`. False when
    /// there is no record for the user yet: then `new` is needed, a fresh one. `EAGAIN`.
    mutating func takeUserPlace(
        of user: UInt32, limit: UInt64, isPrivileged: Bool, new: inout Ref<UserPlaces>?
    ) throws(Errno) -> Bool {
        if let record = places(of: user) {
            let has = record.object.count.withValue(&self) { $0.processes }
            if has >= limit && !isPrivileged { throw .EAGAIN }
            record.object.count.withValue(&self) { $0.processes += 1 }
            return true
        }
        guard let record = new.take() else { return false }
        if limit == 0 && !isPrivileged { throw .EAGAIN }
        var next: Ref<UserPlaces>? = exchange(&users, with: record.share())
        record.object.count.withValue(&self) {
            $0.processes = 1
            $0.next = next.take()
        }
        return true
    }

    /// One process of `user` is no more.
    mutating func giveUserPlaceBack(of user: UInt32) {
        var before: Ref<UserPlaces>? = nil
        var at = users?.share()
        while let record = at {
            if record.object.user != user {
                at = record.object.count.withValue(&self) { $0.next?.share() }
                before = consume record
                continue
            }
            var next: Ref<UserPlaces>? = nil
            let isLast = record.object.count.withValue(&self) { count in
                precondition(count.processes > 0, "a user's process is given back twice")
                count.processes -= 1
                if count.processes == 0 { next = count.next.take() }
                return count.processes == 0
            }
            if !isLast { return }
            if let before = before.take() {
                before.object.count.withValue(&self) { $0.next = next.take() }
            } else {
                users = next.take()
            }
            return
        }
        preconditionFailure("a user without processes gives one back")
    }

    /// How many processes of `user` are counted, for a test.
    public mutating func processCount(of user: UInt32) -> UInt64 {
        guard let record = places(of: user) else { return 0 }
        return record.object.count.withValue(&self) { $0.processes }
    }
}
