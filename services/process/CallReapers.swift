// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Vfs

// `procctl`'s reaper commands (sys/kern/kern_procctl.c). A reaper's descendants are those on
// its list, and on the lists of the reapers among them. All under the tree's lock.

/// `struct procctl_reaper_status`.
public struct ReaperStatus: BitwiseCopyable, Sendable {
    /// `REAPER_STATUS_OWNED` (1) and `_REALINIT` (2).
    public var flags: UInt32 = 0
    public var children: UInt32 = 0
    public var descendants: UInt32 = 0
    public var reaper: Int32 = 0
    /// Its first child, or else the first of its list, or -1.
    public var first: Int32 = -1
}

/// `struct procctl_reaper_pidinfo`.
public struct ReapedProcess: BitwiseCopyable, Sendable {
    public var process: Int32 = 0
    public var subtree: Int32 = 0
    /// `REAPER_PIDINFO_VALID` 1, `_CHILD` 2, `_REAPER` 4, `_ZOMBIE` 8, `_STOPPED` 16,
    /// `_EXITING` 32.
    public var flags: UInt32 = 0
}

/// What `PROC_REAP_KILL` says back. `failure` is the call's error, with the rest filled.
public struct ReaperKill: Sendable {
    public var killed: UInt32 = 0
    public var firstFailed: Int32 = -1
    public var failure: Errno? = nil
}

extension ProcessTree {
    /// The process that a `procctl` names, 0 for the caller: `ESRCH`, also for one that may
    /// not be seen.
    mutating func named(
        _ pid: Int32, by caller: ProcessRef, _ spinning: inout Spinning
    ) throws(Errno) -> ProcessRef {
        if pid == 0 { return caller }
        guard pid > 0, let target = process(numbered: pid), stage(of: target) == .alive else { throw .ESRCH }
        if target != caller, let refused = hidden(target, from: caller, &spinning) { throw refused }
        return target
    }

    /// The process itself if it is a reaper, else who reaps it.
    mutating func reaperOf(_ member: ProcessRef) -> ProcessRef {
        let (isReaper, above) = withLinks(member) { ($0.isReaper, $0.reaper) }
        return isReaper ? member : above ?? member
    }
}

extension Caller {
    /// `PROC_REAP_ACQUIRE` and `_RELEASE`, which a process asks for itself. `ESRCH`,
    /// `EPERM`, `EBUSY`, `EINVAL`.
    @inline(never) public borrowing func setReaper(
        _ pid: Int32, _ isReaper: Bool, _ context: inout Sleepable
    ) throws(Errno) {
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            if try tree.named(pid, by: caller, &spinning) != caller { throw .EPERM }
            if isReaper {
                try tree.acquireReaper(caller)
            } else {
                try tree.releaseReaper(caller, &spinning)
            }
        }
    }

    /// `PROC_REAP_STATUS`.
    @inline(never) public borrowing func reaperStatus(
        _ pid: Int32, _ context: inout Sleepable
    ) throws(Errno) -> ReaperStatus {
        var status = ReaperStatus()
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            let target = try tree.named(pid, by: caller, &spinning)
            let reaper = tree.reaperOf(target)
            status.reaper = tree.number(of: reaper)
            if reaper == target { status.flags |= 1 }
            if status.reaper == 1 { status.flags |= 2 }
            var at = tree.withLinks(reaper) { $0.firstReapee }
            if let first = at {
                status.first = tree.number(of: tree.withLinks(reaper) { $0.firstChild } ?? first)
            }
            while let one = at {
                let (next, real) = tree.withLinks(one) { ($0.nextReapee, $0.realParent) }
                if real == reaper { status.children += 1 }
                status.descendants += 1
                at = next
            }
        }
        return status
    }

    /// The `index`th of the list of the reaper that `pid` names or has, or nil past its end:
    /// `PROC_REAP_GETPIDS`, one at a time, so that nothing is held while it is copied out.
    @inline(never) public borrowing func reaped(
        _ pid: Int32, at index: UInt32, _ context: inout Sleepable
    ) throws(Errno) -> ReapedProcess? {
        var found: ReapedProcess? = nil
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            let reaper = tree.reaperOf(try tree.named(pid, by: caller, &spinning))
            var at = tree.withLinks(reaper) { $0.firstReapee }
            var left = index
            while left > 0, let one = at {
                at = tree.withLinks(one) { $0.nextReapee }
                left -= 1
            }
            guard let one = at else { return }
            let (real, subtree, isReaper) = tree.withLinks(one) { ($0.realParent, $0.subtree, $0.isReaper) }
            var info = ReapedProcess()
            info.process = tree.number(of: one)
            info.subtree = subtree
            info.flags = 1
            if real == reaper { info.flags |= 2 }
            if isReaper { info.flags |= 4 }
            let stage = tree.stage(of: one)
            if stage == .zombie {
                info.flags |= 8
            } else {
                if tree.isStoppedBySignal(one, &spinning) { info.flags |= 16 }
                if stage == .exiting { info.flags |= 32 }
            }
            found = info
        }
        return found
    }

    /// `PROC_REAP_KILL`: `number` to the children of the reaper that `pid` names or has, or
    /// to all its descendants, or with `subtree` to those below one child. `ESRCH` when
    /// nothing was there.
    @inline(never) public borrowing func killReaped(
        _ pid: Int32, _ number: Signal, childrenOnly: Bool, subtree: Int32?, _ context: inout Sleepable
    ) throws(Errno) -> ReaperKill {
        var result = ReaperKill()
        result.failure = .ESRCH
        var info = SignalInfo(number, .user)
        info.process = process.object.id
        info.user = file.credential.object.realUser
        try processTree.value.withLock(&context) { (tree, spinning) throws(Errno) in
            let caller = ProcessRef(process, &tree)
            let reaper = tree.reaperOf(try tree.named(pid, by: caller, &spinning))
            var at = childrenOnly
                ? tree.withLinks(reaper) { $0.firstChild } : tree.withLinks(reaper) { $0.firstReapee }
            while let one = at {
                let isMeant = childrenOnly || subtree == nil
                    || tree.withLinks(one, { $0.subtree }) == subtree
                let stage = tree.stage(of: one)
                if isMeant && stage != .zombie && stage != .exiting {
                    let refused = tree.refusal(of: number, by: caller, to: one, &spinning)
                    if let refused {
                        // Stock's two ways: for children only the first failure replaces
                        // `ESRCH`, and in a tree the first after a success.
                        if childrenOnly ? result.failure == .ESRCH : result.failure == nil && refused != .ESRCH {
                            result.firstFailed = tree.number(of: one)
                            result.failure = refused
                        }
                    } else {
                        do throws(Errno) {
                            try tree.postSignal(info, to: one, &spinning)
                        } catch {
                            // Nothing must be queued, and the process is there.
                        }
                        result.killed += 1
                        if !childrenOnly { result.failure = nil }
                    }
                }
                if childrenOnly {
                    at = tree.withLinks(one) { $0.nextSibling }
                    continue
                }
                // Down into a reaper's list, else to the next, else up and on.
                let (isReaper, first) = tree.withLinks(one) { ($0.isReaper, $0.firstReapee) }
                if isMeant && isReaper, let first {
                    at = first
                    continue
                }
                var from = one
                at = nil
                while true {
                    let (next, above) = tree.withLinks(from) { ($0.nextReapee, $0.reaper) }
                    if let next {
                        at = next
                        break
                    }
                    guard let above, above != reaper, above != from else { break }
                    from = above
                }
            }
        }
        return result
    }
}
