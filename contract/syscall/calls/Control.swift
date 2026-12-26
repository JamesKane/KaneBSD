// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Terminal
import Vfs

// `ioctl` and `fcntl`: stock's `kern_ioctl`, `kern_fcntl`, and what each kind of file
// answers (`vn_ioctl`, `pipe_ioctl`, `tty_generic_ioctl`, `null_ioctl`).

// MARK: What kind of file

private enum Target: BitwiseCopyable {
    case terminal, pipe, ordinary, device, other
}

private func target(of file: borrowing Use<File>, _ context: inout Sleepable) -> Target {
    if let _ = terminal(of: file, &context) { return .terminal }
    if file.object.kind == .pipe { return .pipe }
    var vnode: Use<Vnode>? = file.vnodeUse()
    var made = Target.other
    switch vnode {
    case .some(let vnode):
        switch vnode.object.kind {
        case .file, .directory: made = .ordinary
        case .characterDevice: made = .device
        default: break
        }
    case .none: break
    }
    vnode.take()?.end(&context)
    return made
}

/// `FIONBIO` and `FIOASYNC` with `value`: whether the file can. The mode is the caller's to
/// set.
private func allow(
    _ file: borrowing Use<File>, _ code: Ioctl, _ value: Int32, _ context: inout Sleepable
) throws(Errno) {
    switch target(of: file, &context) {
    case .terminal, .pipe, .ordinary: return
    case .device:
        // Stock's `null`, `zero`, `full` and `random` signal nothing.
        if code.rawValue == FILIO.FIOASYNC.rawValue && value != 0 { throw .EINVAL }
    case .other: throw .ENOTTY
    }
}

/// Changes `O_NONBLOCK` or `O_ASYNC`, after asking the file if that is a change.
private func setMode(
    _ file: borrowing Use<File>, _ code: Ioctl, _ flag: OpenMode, _ wanted: Bool, _ context: inout Sleepable
) throws(Errno) {
    if file.object.mode.contains(flag) == wanted { return }
    try allow(file, code, wanted ? 1 : 0, &context)
    var mode = file.object.mode
    if wanted { mode = mode | flag } else { mode.remove(flag) }
    file.object.setMode(mode)
}

// MARK: ioctl

/// The kernel's copy of a call's data. What is longer than any code answered here is only
/// read, so that `EFAULT` comes first, as stock's.
private typealias IoctlData = InlineArray<16, UInt64>

private func copyInData(
    _ call: borrowing IoctlCall, _ data: inout IoctlData, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let size = call.size, copiesIn = call.code.copiesIn, from = call.data
    if size == 0 || !copiesIn { return }
    var done = 0
    while done < size {
        let part = min(size - done, 128)
        var chunk = IoctlData(repeating: 0)
        var elements = chunk.mutableSpan
        var bytes = elements.mutableBytes
        var into = bytes._mutatingExtracting(0..<part)
        try caller.space.object.copyIn(try UserRange(from &+ UInt(done), count: part), into: &into, &context)
        if done == 0 { data = chunk }
        done += part
    }
}

// The data is read and written as words, the machine being little-endian.

private func put(_ value: Int32, _ data: inout IoctlData) { data[0] = UInt64(UInt32(bitPattern: value)) }

private func int(_ data: borrowing IoctlData) -> Int32 { Int32(truncatingIfNeeded: data[0]) }

/// Stock's `struct termios`: four words of flags, twenty characters and two speeds, 44
/// bytes.
private func put(_ termios: Termios, _ data: inout IoctlData) {
    var words = InlineArray<11, UInt32>(repeating: 0)
    words[0] = termios.input
    words[1] = termios.output
    words[2] = termios.control
    words[3] = termios.local
    for index in 0..<20 { words[4 + index / 4] |= UInt32(termios.characters[index]) << (8 * (index % 4)) }
    words[9] = termios.inputSpeed
    words[10] = termios.outputSpeed
    for index in 0..<11 { data[index / 2] |= UInt64(words[index]) << (32 * (index % 2)) }
}

private func termios(_ data: borrowing IoctlData) -> Termios {
    var words = InlineArray<11, UInt32>(repeating: 0)
    for index in 0..<11 { words[index] = UInt32(truncatingIfNeeded: data[index / 2] >> (32 * (index % 2))) }
    var made = Termios()
    made.input = words[0]
    made.output = words[1]
    made.control = words[2]
    made.local = words[3]
    for index in 0..<20 { made.characters[index] = UInt8(truncatingIfNeeded: words[4 + index / 4] >> (8 * (index % 4))) }
    made.inputSpeed = words[9]
    made.outputSpeed = words[10]
    return made
}

private func windowSize(_ data: borrowing IoctlData) -> WindowSize {
    let word = data[0]
    return WindowSize(rows: UInt16(truncatingIfNeeded: word), columns: UInt16(truncatingIfNeeded: word >> 16),
                      widthPixels: UInt16(truncatingIfNeeded: word >> 32),
                      heightPixels: UInt16(truncatingIfNeeded: word >> 48))
}

/// Stock's `tty_generic_ioctl`, and the `FIO*` ones of a terminal.
@inline(never) private func terminalControl(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ code: Ioctl, _ data: inout IoctlData,
    _ context: inout Sleepable
) throws(Failure) {
    switch code.rawValue {
    case FILIO.FIONREAD.rawValue: put(Int32(clamping: tty.object.inputAvailable(&context)), &data)
    case FILIO.FIONWRITE.rawValue, TTYCOM.TIOCOUTQ.rawValue:
        put(Int32(clamping: tty.object.outputQueued(&context)), &data)
    case FILIO.FIOGETOWN.rawValue: put(Int32(0), &data)
    case FILIO.FIOSETOWN.rawValue:
        if int(data) != 0 { throw .errno(notBuilt("an owner for SIGIO")) }
    case FILIO.FIODTYPE.rawValue: put(Int32(4), &data)  // `D_TTY`
    case TTYCOM.TIOCGETA.rawValue: put(tty.object.attributes(&context), &data)
    case TTYCOM.TIOCSETA.rawValue, TTYCOM.TIOCSETAW.rawValue, TTYCOM.TIOCSETAF.rawValue:
        let when: SetWhen = code.rawValue == TTYCOM.TIOCSETA.rawValue ? .now
            : code.rawValue == TTYCOM.TIOCSETAW.rawValue ? .drained : .drainedAndFlushed
        try tty.object.setAttributes(termios(data), when, &context)
    // `TTYDISC`: there is no other discipline.
    case TTYCOM.TIOCGETD.rawValue: put(Int32(0), &data)
    case TTYCOM.TIOCGPGRP.rawValue:
        put(try or { () throws(Errno) in try tty.object.foregroundGroup(&context) }, &data)
    case TTYCOM.TIOCSPGRP.rawValue: try tty.object.setForegroundGroup(int(data), &context)
    case TTYCOM.TIOCGSID.rawValue:
        put(try or { () throws(Errno) in try tty.object.sessionNumber(&context) }, &data)
    case TTYCOM.TIOCSCTTY.rawValue: try or { () throws(Errno) in try tty.object.setControlling(&context) }
    case TTYCOM.TIOCNOTTY.rawValue: try or { () throws(Errno) in try tty.object.dropControlling(&context) }
    case TTYCOM.TIOCFLUSH.rawValue:
        // `FREAD` and `FWRITE`; neither means both.
        var which = int(data)
        if which == 0 { which = 3 }
        try tty.object.flush(input: which & 1 != 0, output: which & 2 != 0, &context)
    case TTYCOM.TIOCDRAIN.rawValue: try tty.object.drain(&context)
    case TTYCOM.TIOCGWINSZ.rawValue:
        let size = tty.object.windowSize(&context)
        data[0] = UInt64(size.rows) | UInt64(size.columns) << 16 | UInt64(size.widthPixels) << 32
            | UInt64(size.heightPixels) << 48
    case TTYCOM.TIOCSWINSZ.rawValue:
        try tty.object.setWindowSize(windowSize(data), &context)
    case TTYCOM.TIOCEXCL.rawValue: try tty.object.setExclusive(true, &context)
    case TTYCOM.TIOCNXCL.rawValue: try tty.object.setExclusive(false, &context)
    case TTYCOM.TIOCSTOP.rawValue: try tty.object.setStopped(true, &context)
    case TTYCOM.TIOCSTART.rawValue: try tty.object.setStopped(false, &context)
    case TTYCOM.TIOCSTI.rawValue:
        try tty.object.inject(UInt8(truncatingIfNeeded: data[0]), isRead: file.object.mode.contains(.read), &context)
    default: throw .errno(.ENOTTY)
    }
}

/// What the file answers, once `kern_ioctl` has let the call through.
@inline(never) private func control(
    _ file: borrowing Use<File>, _ code: Ioctl, _ data: inout IoctlData, _ context: inout Sleepable
) throws(Failure) {
    if let tty = terminal(of: file, &context) {
        return try terminalControl(tty, file, code, &data, &context)
    }
    let kind = target(of: file, &context)
    switch (code.rawValue, kind) {
    case (FILIO.FIONREAD.rawValue, .ordinary):
        // The size less the offset, as an `int`.
        let size = try file.status(&context).size
        var offset: Int64 = 0
        if file.object.isSeekable { offset = try file.seek(0, .current, &context) }
        put(Int32(truncatingIfNeeded: Int64(bitPattern: UInt64(size)) &- offset), &data)
    case (FILIO.FIONREAD.rawValue, .pipe):
        var bytes: Int32 = 0
        if file.object.mode.contains(.read) { bytes = Int32(clamping: try file.status(&context).size) }
        put(bytes, &data)
    // A pipe has no owner and no terminal's group until one is set.
    case (FILIO.FIOGETOWN.rawValue, .pipe), (TTYCOM.TIOCGPGRP.rawValue, .pipe): put(Int32(0), &data)
    case (FILIO.FIOSETOWN.rawValue, .pipe), (TTYCOM.TIOCSPGRP.rawValue, .pipe):
        if int(data) != 0 { throw .errno(notBuilt("an owner for SIGIO")) }
    case (FILIO.FIODTYPE.rawValue, .device): put(Int32(0), &data)
    default: throw .errno(.ENOTTY)
    }
}

private func notBuilt(_ what: StaticString) -> Errno {
    log("syscall: this is not built yet: \(what)")
    return .EOPNOTSUPP
}

/// `FIOCLEX` and `FIONCLEX`, `FIONBIO` and `FIOASYNC`, and then the file.
@inline(never) private func performIoctl(
    _ file: borrowing Use<File>, _ call: borrowing IoctlCall, _ data: inout IoctlData, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) {
    let code = call.code, descriptor = call.file
    switch code.rawValue {
    case FILIO.FIOCLEX.rawValue, FILIO.FIONCLEX.rawValue:
        try or { () throws(Errno) in
            var flags = try caller.file.files.object.flags(descriptor, &context)
            if code.rawValue == FILIO.FIOCLEX.rawValue {
                flags = flags | .closeOnExec
            } else {
                flags.remove(.closeOnExec)
            }
            try caller.file.files.object.setFlags(descriptor, flags, &context)
        }
    case FILIO.FIONBIO.rawValue, FILIO.FIOASYNC.rawValue:
        let wanted = int(data) != 0
        let flag: OpenMode = code.rawValue == FILIO.FIONBIO.rawValue ? .doNotWait : .signals
        try or { () throws(Errno) in try setMode(file, code, flag, wanted, &context) }
    default:
        try control(file, code, &data, &context)
    }
}

extension IoctlCall: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        var data = IoctlData(repeating: 0)
        // A code that says it has an `int` and copies nothing: the word is the value.
        if let value { put(value, &data) }
        try or { () throws(Errno) in try copyInData(self, &data, caller, &context) }
        let opened = try or { () throws(Errno) in
            try caller.file.files.object.file(file, control: ControlCode(UInt32(code.rawValue)), &context)
        }
        var failure: Failure? = nil
        do throws(Failure) {
            try performIoctl(opened, self, &data, caller, &context)
        } catch {
            failure = error
        }
        opened.end(&context)
        if let failure { throw failure }
        // What copies out is at most 128 bytes here, as every code answered above.
        if code.copiesOut && size != 0 {
            let count = min(size, 128)
            let to = self.data
            try or { () throws(Errno) in
                try send(data.span.bytes.extracting(0..<count), to: to, caller, &context)
            }
        }
        return .value(0)
    }
}

// MARK: fcntl

/// `F_GETFL`: stock's `OFLAGS`, and `FHASLOCK`.
private func statusFlags(_ file: borrowing Use<File>) -> UInt32 {
    let mode = file.object.mode
    var flags: UInt32 = mode.contains(.run) ? 0x4_0000 : mode.contains(.read) && mode.contains(.write) ? 2
        : mode.contains(.write) ? 1 : 0
    if mode.contains(.append) { flags |= 0x8 }
    if mode.contains(.doNotWait) { flags |= 0x4 }
    if mode.contains(.signals) { flags |= 0x40 }
    if mode.contains(.synchronise) { flags |= 0x80 }
    if mode.contains(.synchroniseData) { flags |= 0x100_0000 }
    if mode.contains(.direct) { flags |= 0x1_0000 }
    if mode.contains(.readAhead) { flags |= 0x200 }
    if mode.contains(.sharedMemoryHint) { flags |= 0x100 }
    if file.heldLock != .none { flags |= 0x4000 }
    return flags
}

private func setStatusFlags(
    _ file: borrowing Use<File>, _ argument: UInt, _ context: inout Sleepable
) throws(Errno) {
    let flags = UInt32(truncatingIfNeeded: argument)
    let old = file.object.mode
    var new = old
    // amd64's kernel is built for FreeBSD 7 and older too, which lets `O_NOFOLLOW`'s bit be
    // set and not `O_DSYNC`'s.
    #if arch(x86_64)
    let (extra, extraFlag): (UInt32, OpenMode) = (0x100, .sharedMemoryHint)
    #else
    let (extra, extraFlag): (UInt32, OpenMode) = (0x100_0000, .synchroniseData)
    #endif
    for (bit, flag) in [(0x8, OpenMode.append), (0x80, .synchronise), (0x200, .readAhead), (0x1_0000, .direct),
                        (extra, extraFlag)] as InlineArray<5, (UInt32, OpenMode)> {
        if flags & bit != 0 { new = new | flag } else { new.remove(flag) }
    }
    // The two that the file is asked about, `O_NONBLOCK` first. A refusal changes nothing.
    let waits = flags & 0x4 != 0, signals = flags & 0x40 != 0
    if waits != old.contains(.doNotWait) { try allow(file, FILIO.FIONBIO, waits ? 1 : 0, &context) }
    if signals != old.contains(.signals) { try allow(file, FILIO.FIOASYNC, signals ? 1 : 0, &context) }
    if waits { new = new | .doNotWait } else { new.remove(.doNotWait) }
    if signals { new = new | .signals } else { new.remove(.signals) }
    file.object.setMode(new)
}

/// `F_GETOWN` and `F_SETOWN`: only a pipe and a terminal keep an owner.
private func owner(
    _ file: borrowing Use<File>, set: Int32?, _ context: inout Sleepable
) throws(Errno) -> UInt {
    switch target(of: file, &context) {
    case .pipe, .terminal: break
    default: throw .ENOTTY
    }
    if let set, set != 0 { throw notBuilt("an owner for SIGIO") }
    return 0
}

/// Stock's `F_GETFL`, `F_SETFL`, `F_GETOWN` and `F_SETOWN`.
@inline(never) private func fileCommand(
    _ command: Int32, _ descriptor: Descriptor, _ argument: UInt, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) -> UInt {
    let needed: FcntlRights = command == 3 ? .getStatus : command == 4 ? .setStatus
        : command == 5 ? .getOwner : .setOwner
    let file = try caller.file.files.object.file(descriptor, command: needed, &context)
    var result: UInt = 0
    var failure: Errno? = nil
    do throws(Errno) {
        switch command {
        case 3: result = UInt(statusFlags(file))
        case 4: try setStatusFlags(file, argument, &context)
        case 5: result = try owner(file, set: nil, &context)
        default: result = try owner(file, set: Int32(truncatingIfNeeded: argument), &context)
        }
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
    return result
}

/// The record locks of POSIX, which are not built: what stock looks at before it takes one,
/// and then `EINVAL`.
@inline(never) private func recordLock(
    _ descriptor: Descriptor, _ argument: UInt, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    // `struct flock` is 32 bytes.
    _ = try caller.space.object.read(InlineArray<4, UInt64>.self, UserInput(truncatingIfNeeded: argument), &context)
    let file = try caller.file.files.object.file(descriptor, .CAP_FLOCK, &context)
    var vnode: Use<Vnode>? = file.vnodeUse()
    var isVnode = false
    switch vnode {
    case .some: isVnode = true
    case .none: break
    }
    vnode.take()?.end(&context)
    file.end(&context)
    if !isVnode { throw .EBADF }
    _ = notBuilt("fcntl's record locks")
    throw .EINVAL
}

/// `F_RDAHEAD`, `F_READAHEAD` and `F_ISUNIONSTACK`: nothing to do, on what they are for.
private func advice(
    _ descriptor: Descriptor, filesOnly: Bool, readsAhead: Bool?, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) {
    let file = try caller.file.files.object.file(descriptor, .none, &context)
    var vnode: Use<Vnode>? = file.vnodeUse()
    var failure: Errno? = nil
    switch vnode {
    case .some(let vnode):
        if filesOnly && vnode.object.kind != .file { failure = .ENOTTY }
    case .none: failure = .EBADF
    }
    vnode.take()?.end(&context)
    if failure == nil, let readsAhead {
        var mode = file.object.mode
        if readsAhead { mode = mode | .readAhead } else { mode.remove(.readAhead) }
        file.object.setMode(mode)
    }
    file.end(&context)
    if let failure { throw failure }
}

extension Fcntl: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, argument = argument, command = command
        let limit = caller.file.mostDescriptors
        // Stock takes the argument of the copies as an `int`.
        let number = Int32(truncatingIfNeeded: argument)
        let value = try or { () throws(Errno) -> UInt in
            let files = caller.file.files.share()
            var result: UInt = 0
            var failure: Errno? = nil
            do throws(Errno) {
                switch command {
                case 0, 17, 23:  // `F_DUPFD`, `_CLOEXEC`, `_CLOFORK`
                    let flags: DescriptorFlags = command == 17 ? .closeOnExec : command == 23 ? .closeOnFork : .none
                    result = UInt(truncatingIfNeeded: try files.object.duplicate(
                        descriptor, minimum: Int(number), flags, limit: limit, &context).rawValue)
                case 10, 18:  // `F_DUP2FD`, `_CLOEXEC`
                    let flags: DescriptorFlags = command == 18 ? .closeOnExec : .none
                    result = UInt(truncatingIfNeeded: try files.object.duplicate(
                        descriptor, onto: Descriptor(number), flags, limit: limit, &context).rawValue)
                case 1: result = UInt(try files.object.flags(descriptor, &context).rawValue)
                case 2:
                    let flags = DescriptorFlags(rawValue: UInt32(truncatingIfNeeded: argument) & 7)
                    try files.object.setFlags(descriptor, flags, &context)
                case 3, 4, 5, 6: result = try fileCommand(command, descriptor, argument, caller, &context)
                case 7, 8, 9, 11, 12, 13: try recordLock(descriptor, argument, caller, &context)
                // `F_READAHEAD`, of which a negative argument stops it, and `F_RDAHEAD`.
                case 15: try advice(descriptor, filesOnly: true, readsAhead: Int(bitPattern: argument) >= 0, caller, &context)
                case 16: try advice(descriptor, filesOnly: true, readsAhead: true, caller, &context)
                case 21: try advice(descriptor, filesOnly: false, readsAhead: nil, caller, &context)
                default:
                    // `F_DUP3FD`, with the flags above the command.
                    if command & 0xffff != 24 { throw .EINVAL }
                    let asked = UInt32(bitPattern: command) >> 16
                    if asked & ~5 != 0 { throw .EINVAL }
                    result = UInt(truncatingIfNeeded: try files.object.duplicate(
                        descriptor, onto: Descriptor(number), DescriptorFlags(rawValue: asked), limit: limit,
                        &context).rawValue)
                }
            } catch {
                failure = error
            }
            files.end(&context)
            if let failure { throw failure }
            return result
        }
        return .value(value)
    }
}
