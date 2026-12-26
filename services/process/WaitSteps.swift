// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// What `wait` looks for, and takes: stock's `kern_wait6` and `proc_to_reap`
// (docs/lld/process-lifecycle.md, Wait). All of it under the tree's lock, against the same
// world as TreeSteps.swift. The sleep is the caller's.

/// What one look at the children found.
public enum WaitLook: Equatable, Sendable {
    /// The report is filled in.
    case found
    /// Some child fits, and has nothing to report yet.
    case nothing
    /// None fits: `ECHILD`.
    case noChild
}

extension TreeFamily where Self: ~Copyable {
    /// Stock's `wait6_checkopt`. `EINVAL`.
    public static func check(_ options: WaitOptions) throws(Errno) {
        if !WaitOptions.all.contains(options) { throw .EINVAL }
        if options & (.exited | .stopped | .continued | .trapped) == .none { throw .EINVAL }
    }

    /// Stock's `WAIT_MYPGRP`, once, before the first look.
    public mutating func resolve(_ selection: WaitSelection, for waiter: Member) -> WaitSelection {
        if Int32(truncatingIfNeeded: selection.id) != 0
            || (selection.kind != WaitSelection.processKind && selection.kind != WaitSelection.groupKind) {
            return selection
        }
        guard let own = group(of: waiter) else { return selection }
        return WaitSelection(kind: WaitSelection.groupKind, id: Int64(number(ofGroup: own)))
    }

    /// The filters of stock's `proc_to_reap`.
    private mutating func fits(
        _ child: Member, _ selection: WaitSelection, _ options: WaitOptions, _ spinning: inout Spinning
    ) -> Bool {
        let wanted = Int32(truncatingIfNeeded: selection.id)
        switch selection.kind {
        case WaitSelection.allKind:
            break
        case WaitSelection.processKind:
            if number(of: child) != wanted { return false }
        case WaitSelection.groupKind:
            guard let group = group(of: child), number(ofGroup: group) == wanted else { return false }
        case WaitSelection.sessionKind:
            guard let group = group(of: child), number(ofSession: session(of: group)) == wanted else { return false }
        case WaitSelection.userKind:
            if users(of: child, &spinning).user != UInt32(bitPattern: wanted) { return false }
        case WaitSelection.groupIdKind:
            if users(of: child, &spinning).group != UInt32(bitPattern: wanted) { return false }
        case WaitSelection.jailKind:
            // There is one jail so far, stock's `prison0`.
            if wanted != 0 { return false }
        default:
            return false
        }
        if !options.contains(.exited) && stage(of: child) == .zombie { return false }
        // Every child ends with `SIGCHLD`, so none is a `linux_clone`'s.
        return !options.contains(.linuxClone)
    }

    /// One look: the first child in the list that fits and has something to report. A zombie
    /// is collected, and a stop or a continue is taken, unless `options` has `noWait`.
    /// `waiter`'s group is resolved already.
    public mutating func look(
        _ waiter: Member, _ selection: WaitSelection, _ options: WaitOptions, _ report: inout ChildReport,
        _ spinning: inout Spinning
    ) -> WaitLook {
        var isAny = false
        var at = withLinks(waiter) { $0.firstChild }
        while let child = at {
            at = withLinks(child) { $0.nextSibling }
            if !fits(child, selection, options, &spinning) { continue }
            isAny = true
            if stage(of: child) == .zombie {
                fill(&report, about: child, &spinning)
                if !options.contains(.noWait) { collect(child, &spinning) }
                return .found
            }
            if reportAlive(child, of: waiter, options, &report, &spinning) { return .found }
            // Stock fills `wait6`'s `siginfo` for every child that fits, before it looks what
            // there is to tell of it: with `WNOHANG` the program sees the last one.
            fill(&report, about: child, &spinning)
            report.code = .exited
        }
        if !isAny {
            // One that a debugger has keeps `wait` from `ECHILD`.
            at = withLinks(waiter) { $0.firstOrphan }
            while let child = at {
                if fits(child, selection, options, &spinning) { return .nothing }
                at = withLinks(child) { $0.nextOrphan }
            }
        }
        return isAny ? .nothing : .noChild
    }

    @inline(never) private mutating func fill(
        _ report: inout ChildReport, about child: Member, _ spinning: inout Spinning
    ) {
        report = ChildReport()
        report.process = number(of: child)
        report.user = users(of: child, &spinning).user
        report.children = childrensUsage(of: child)
        guard let ended = ended(of: child) else { return }
        report.code = ended.status.code
        report.value = ended.status.value
        report.status = ended.status.waitStatus
        report.own = ended.own
        report.own.add(ended.children)
        report.children = ended.children
    }

    /// Stock's `wait6_check_alive`.
    private mutating func reportAlive(
        _ child: Member, of waiter: Member, _ options: WaitOptions, _ report: inout ChildReport,
        _ spinning: inout Spinning
    ) -> Bool {
        let consume = !options.contains(.noWait)
        var code = SignalInfo.Code.none
        var value: Int32 = 0
        if options.contains(.trapped) && withLinks(child, { $0.debugger != nil }),
           let signal = takeStopReport(child, consume: consume, &spinning) {
            (code, value) = (.trapped, signal.rawValue)
        } else if options.contains(.stopped), let signal = takeStopReport(child, consume: consume, &spinning) {
            (code, value) = (.stopped, signal.rawValue)
        } else if options.contains(.continued) && takeContinuedReport(child, consume: consume, &spinning) {
            (code, value) = (.continued, Signal.resume.rawValue)
        } else {
            return false
        }
        fill(&report, about: child, &spinning)
        report.code = code
        report.value = value
        report.status = code == .continued ? Signal.resume.rawValue : value << 8 | 0o177
        // `kern.wait_dequeue_sigchld`.
        if consume && parentOf(child) == waiter { withdrawChildSignal(child, &spinning) }
        return true
    }
}
