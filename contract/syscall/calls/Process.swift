// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Vfs

// Processes (sys/kern/kern_fork.c, kern_exit.c, kern_prot.c, kern_procctl.c).

/// The service's `fork` for the running thread. The child's frame has its own result.
private func fork(_ options: ForkOptions, _ context: inout Sleepable) throws(Failure) -> Reply {
    var child: Int32 = 0
    try withThread { (thread) throws(Failure) in child = try forkProcess(thread, options, &context) }
    return .pair(UInt(truncatingIfNeeded: child), 0)
}

extension Fork: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try fork(.fork, &context)
    }
}

extension Vfork: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try fork(.vfork, &context)
    }
}

extension Rfork: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        if isSpawn { return try fork(.spawn, &context) }
        // Kernel threads of one process's kind, and signal tables that are shared: not built.
        if asksMore { throw .errno(.EOPNOTSUPP) }
        if flags & Self.process == 0 {
            // A table of its own for the caller: not built.
            if flags & (Self.copyDescriptors | Self.cleanDescriptors) != 0 { throw .errno(.EOPNOTSUPP) }
            // Stock's second result of `rfork` is 0, whatever the third register had.
            return .pair(0, 0)
        }
        var options = ForkOptions(rawValue: 0)
        if flags & Self.copyDescriptors != 0 { options = options | .copyDescriptors }
        if flags & Self.cleanDescriptors != 0 { options = options | .cleanDescriptors }
        if flags & Self.shareMemory != 0 { options = options | .shareMemory }
        if flags & Self.parentWaits != 0 { options = options | .parentWaits }
        if flags & Self.noWait != 0 { options = options | .noWait }
        return try fork(options, &context)
    }
}

/// `struct rusage`: two `timeval`s and fourteen `long`s.
private func words(of usage: ResourceUsage) -> InlineArray<18, UInt64> {
    var words = InlineArray<18, UInt64>(repeating: 0)
    words[0] = usage.userTime / 1_000_000_000
    words[1] = usage.userTime % 1_000_000_000 / 1000
    words[2] = usage.systemTime / 1_000_000_000
    words[3] = usage.systemTime % 1_000_000_000 / 1000
    words[4] = usage.residentSet
    words[8] = usage.faultsWithoutRead
    words[9] = usage.faultsWithRead
    words[11] = usage.blocksRead
    words[12] = usage.blocksWritten
    words[13] = usage.messagesSent
    words[14] = usage.messagesReceived
    words[15] = usage.signals
    words[16] = usage.switchesByWaiting
    words[17] = usage.switchesByOthers
    return words
}

func writeUsage(
    _ usage: ResourceUsage, to: UInt, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    try copyOut(words(of: usage), to: to, of: caller, &context)
}

extension Wait4: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        var report = ChildReport()
        // `WEXITED` and `WTRAPPED`, which `wait4` always means.
        let found = try waitForChild(
            of: caller.process, .ofWait4(pid), WaitOptions(rawValue: options | 0x30), &report, &context)
        if !found { return .value(0) }
        try or { () throws(Errno) in
            if status.rawValue != 0 {
                try copyOut(UInt32(bitPattern: report.status), to: status, of: caller, &context)
            }
            if usage.rawValue != 0 { try writeUsage(report.own, to: usage.rawValue, of: caller, &context) }
        }
        return .value(UInt(truncatingIfNeeded: report.process))
    }
}

extension Wait6: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        var report = ChildReport()
        let found = try waitForChild(
            of: caller.process, WaitSelection(kind: kind, id: id), WaitOptions(rawValue: options), &report, &context)
        try or { () throws(Errno) in
            if found { try copyOutReport(report, caller, &context) }
            if info.rawValue != 0 {
                // Without a child to report, the last that fits, or zeros.
                let words = report.process != 0
                    ? signalInformation(
                        signal: Signal.child.rawValue, code: report.code.rawValue, process: report.process,
                        user: report.user, status: report.value)
                    : InlineArray<10, UInt64>(repeating: 0)
                try copyOut(words, to: info.rawValue, of: caller, &context)
            }
        }
        return .value(found ? UInt(truncatingIfNeeded: report.process) : 0)
    }

    /// The status, and `struct __wrusage`: its own usage and its children's.
    @inline(never) private borrowing func copyOutReport(
        _ report: ChildReport, _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Errno) {
        if status.rawValue != 0 {
            try copyOut(UInt32(bitPattern: report.status), to: status, of: caller, &context)
        }
        if usage.rawValue != 0 {
            try writeUsage(report.own, to: usage.rawValue, of: caller, &context)
            try writeUsage(report.children, to: usage.rawValue &+ 144, of: caller, &context)
        }
    }
}

extension Getpgrp: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let group = try or { () throws(Errno) in try processGroup(of: 0, for: caller.process, &context) }
        return .value(UInt(truncatingIfNeeded: group))
    }
}

extension Getpgid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let group = try or { () throws(Errno) in try processGroup(of: pid, for: caller.process, &context) }
        return .value(UInt(truncatingIfNeeded: group))
    }
}

extension Getsid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let session = try or { () throws(Errno) in try sessionNumber(of: pid, for: caller.process, &context) }
        return .value(UInt(truncatingIfNeeded: session))
    }
}

extension Setsid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let session = try or { () throws(Errno) in try startSession(of: caller.process, &context) }
        return .value(UInt(truncatingIfNeeded: session))
    }
}

extension Setpgid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try setProcessGroup(by: caller.process, of: pid, to: group, &context) }
        return .value(0)
    }
}

extension Getlogin: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let login = caller.loginName(&context)
        var count = 0
        while count < loginNameBytes - 1 && login[count] != 0 { count += 1 }
        count += 1
        if count > length { throw .errno(.ERANGE) }
        try or { () throws(Errno) in
            try caller.space.object.copyOut(
                login.span.extracting(first: count).bytes, to: try UserRange(name.rawValue, count: count), &context)
        }
        return .value(0)
    }
}

extension Setlogin: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            try caller.file.credential.object.check(.PRIV_PROC_SETLOGIN)
            var login = InlineArray<33, UInt8>(repeating: 0)
            try readName(&login, caller, &context)
            caller.setLoginName(login, &context)
        }
        return .value(0)
    }

    @inline(never) private borrowing func readName(
        _ login: inout InlineArray<33, UInt8>, _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Errno) {
        var span = login.mutableSpan
        var bytes = span.mutableBytes
        do throws(Errno) {
            _ = try caller.space.object.copyInString(name, into: &bytes, &context)
        } catch {
            throw error == .ENAMETOOLONG ? .EINVAL : error
        }
    }
}

// MARK: procctl

/// `PROC_REAP_GETPIDS`: up to `count` of `struct procctl_reaper_pidinfo`, 72 bytes each.
@inline(never) private func reapedList(
    _ pid: Int32, _ data: UInt, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    // `struct procctl_reaper_pids`: the count, padding, and the list's address.
    var request = InlineArray<9, UInt64>(repeating: 0)
    try copyIn(&request, count: 72, from: data, of: caller, &context)
    let count = UInt32(truncatingIfNeeded: request[0])
    var at = UInt(request[8])
    var index: UInt32 = 0
    while index < count {
        guard let one = try caller.reaped(pid, at: index, &context) else { break }
        var entry = InlineArray<9, UInt64>(repeating: 0)
        entry[0] = UInt64(UInt32(bitPattern: one.process)) | UInt64(UInt32(bitPattern: one.subtree)) << 32
        entry[1] = UInt64(one.flags)
        try copyOut(entry, to: at, of: caller, &context)
        at &+= 72
        index += 1
    }
}

/// `PROC_REAP_KILL`: `struct procctl_reaper_kill`, which is written back also when it fails.
@inline(never) private func reapKill(
    _ pid: Int32, _ data: UInt, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    var request = InlineArray<10, UInt64>(repeating: 0)
    try copyIn(&request, count: 80, from: data, of: caller, &context)
    var failure: Errno? = nil
    do throws(Errno) {
        let number = Int32(truncatingIfNeeded: request[0])
        let flags = UInt32(truncatingIfNeeded: request[0] >> 32)
        // `REAPER_KILL_CHILDREN` (1) and `_SUBTREE` (2), not both.
        guard let signal = Signal(number), flags & ~3 == 0, flags != 3 else { throw .EINVAL }
        let subtree = flags & 2 != 0 ? Int32(truncatingIfNeeded: request[1]) : nil
        let result = try caller.killReaped(
            pid, signal, childrenOnly: flags & 1 != 0, subtree: subtree, &context)
        request[1] = request[1] & 0xffff_ffff | UInt64(result.killed) << 32
        request[2] = request[2] & ~0xffff_ffff | UInt64(UInt32(bitPattern: result.firstFailed))
        failure = result.failure
    } catch {
        failure = error
    }
    do throws(Errno) {
        try copyOut(request, to: data, of: caller, &context)
    } catch {
        if failure == nil { failure = error }
    }
    if let failure { throw failure }
}

@inline(never) private func control(
    _ call: borrowing Procctl, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let (kind, id, command, data) = (call.kind, call.id, call.command, call.data)
    let own = Int64(caller.process.object.id)
    let isOwn = kind == 0 && (id == 0 || id == own)
    // Stock's commands are 1 to 24. In capability mode it allows the caller itself, and no
    // command of the reaper's.
    let isKnown = command >= 1 && command <= 24
    let isReaping = command >= 2 && command <= 6
    if caller.file.credential.object.isInCapabilityMode && (!isOwn || isReaping) { throw .ECAPMODE }
    if !isKnown { throw .EINVAL }
    if !isReaping { throw .EOPNOTSUPP }
    if (command == 2 || command == 3) && data != 0 { throw .EINVAL }
    var request = InlineArray<10, UInt64>(repeating: 0)
    if command >= 5 { try copyIn(&request, count: command == 5 ? 72 : 80, from: data, of: caller, &context) }
    // Each of these is of one process.
    if kind != 0 { throw .EINVAL }
    let pid = Int32(truncatingIfNeeded: id)
    switch command {
    case 2: try caller.setReaper(pid, true, &context)
    case 3: try caller.setReaper(pid, false, &context)
    case 4:
        let status = try caller.reaperStatus(pid, &context)
        // `struct procctl_reaper_status`: five words and padding, 80 bytes.
        request[0] = UInt64(status.flags) | UInt64(status.children) << 32
        request[1] = UInt64(status.descendants) | UInt64(UInt32(bitPattern: status.reaper)) << 32
        request[2] = UInt64(UInt32(bitPattern: status.first))
        try copyOut(request, to: data, of: caller, &context)
    case 5: try reapedList(pid, data, caller, &context)
    default: try reapKill(pid, data, caller, &context)
    }
}

extension Procctl: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try control(self, caller, &context) }
        return .value(0)
    }
}
