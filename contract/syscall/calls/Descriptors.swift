// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Vfs

// More calls on a descriptor: positions, directories, lengths, locks and pipes.

extension CloseRange: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            try caller.file.files.object.closeRange(first, last, marking: marks, &context)
        }
        return .value(0)
    }
}

extension Getdtablesize: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(caller.file.mostDescriptors))
    }
}

extension Lseek: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let file = try lookUp(file, .CAP_SEEK, caller, &context)
        var offset: Int64 = 0
        var failure: Failure? = nil
        do throws(Failure) {
            if !file.object.isSeekable { throw .errno(.ESPIPE) }
            guard let whence = Whence(rawValue: whence) else { throw .errno(.EINVAL) }
            offset = try file.seek(distance, whence, &context)
        } catch {
            failure = error
        }
        file.end(&context)
        if let failure { throw failure }
        return .value(UInt(truncatingIfNeeded: offset))
    }
}

extension Pread: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(request.buffer, request.count)
        let file = try lookUp(request.file, .CAP_PREAD, caller, &context)
        return try read(file, into: buffers, at: request.position, caller, &context)
    }
}

extension Pwrite: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(request.buffer, request.count)
        let file = try lookUp(request.file, .CAP_PWRITE, caller, &context)
        return try write(file, from: buffers, at: request.position, caller, &context)
    }
}

extension Preadv: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(request.vectors, caller, &context)
        let file = try lookUp(request.file, .CAP_PREAD, caller, &context)
        return try read(file, into: buffers, at: request.position, caller, &context)
    }
}

extension Pwritev: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(request.vectors, caller, &context)
        let file = try lookUp(request.file, .CAP_PWRITE, caller, &context)
        return try write(file, from: buffers, at: request.position, caller, &context)
    }
}

// MARK: getdirentries

/// Stock's `d_type`.
private func entryType(_ kind: VnodeKind) -> UInt8 {
    switch kind {
    case .fifo: 1
    case .characterDevice: 2
    case .directory: 4
    case .file: 8
    case .link: 10
    case .socket: 12
    }
}

/// One `struct dirent` at `to`, and its length.
@inline(never) private func writeEntry(
    _ name: RawSpan, _ id: UInt64, _ kind: VnodeKind, _ next: UInt64, to: UInt, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) -> Int {
    let length = DirectoryEntries.stockBytes(name: name.byteCount)
    // Zeros where the structure has padding, and behind the name.
    var words = InlineArray<35, UInt64>(repeating: 0)
    words[0] = id
    words[1] = next
    words[2] = UInt64(length) | UInt64(entryType(kind)) << 16 | UInt64(name.byteCount) << 32
    for index in 0..<name.byteCount {
        words[3 + index / 8] |= UInt64(name.load(fromByteOffset: index, as: UInt8.self)) << (8 * (index % 8))
    }
    try send(words.span.bytes.extracting(0..<length), to: to, caller, &context)
    return length
}

/// Each entry of a part that the directory gave, at `to` and on.
@inline(never) private func writeEntries(
    _ part: RawSpan, to: UInt, _ written: inout Int, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    try DirectoryEntries.forEach(in: part) { (name, id, kind, next) throws(Errno) in
        written += try writeEntry(name, id, kind, next, to: to &+ UInt(written), caller, &context)
    }
}

extension Getdirentries: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let file = try lookUp(file, .CAP_READ, caller, &context)
        var written = 0
        var start: Int64 = 0
        var failure: Failure? = nil
        let to = buffer.rawValue
        do throws(Failure) {
            start = try file.readDirectory(limit: count, &context) { (part, context) throws(Failure) in
                try or { () throws(Errno) in try writeEntries(part, to: to, &written, caller, &context) }
            }
        } catch {
            failure = error
        }
        file.end(&context)
        if let failure { throw failure }
        if base.rawValue != 0 {
            try or { () throws(Errno) in try copyOut(Int(start), to: base, of: caller, &context) }
        }
        return .value(UInt(written))
    }
}

// MARK: Directories, lengths, locks

extension Fchdir: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withVnode(of: file, .CAP_FCHDIR, refusesBeneath: true, caller, &context) { (vnode, context) throws(Failure) in
            // What is mounted on it now is what is meant.
            var mounted = try mountedRoot(on: vnode, &context)
            var failure: Failure? = nil
            do throws(Failure) {
                switch mounted {
                case .some(let root):
                    try checkDirectory(root, caller, &context)
                    caller.file.directories.object.setCurrent(root.share(), &context)
                case .none:
                    try checkDirectory(vnode, caller, &context)
                    caller.file.directories.object.setCurrent(vnode.share(), &context)
                }
            } catch {
                failure = error
            }
            mounted.take()?.end(&context)
            if let failure { throw failure }
        }
        return .value(0)
    }
}

extension Fchroot: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withVnode(of: file, .CAP_FCHROOT, refusesBeneath: true, caller, &context) { (vnode, context) throws(Failure) in
            try changeRoot(vnode, caller, &context)
        }
        return .value(0)
    }
}

extension Ftruncate: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let file = try lookUp(file, .CAP_FTRUNCATE, caller, &context)
        var failure: Failure? = nil
        do throws(Failure) {
            try file.setSize(size, caller.file, &context)
        } catch {
            failure = error
        }
        file.end(&context)
        if let failure { throw failure }
        return .value(0)
    }
}

private func synchronise(
    _ descriptor: Descriptor, dataOnly: Bool, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    try withVnode(of: descriptor, .CAP_FSYNC, caller, &context) { (vnode, context) throws(Failure) in
        try synchroniseFile(vnode, dataOnly: dataOnly, &context)
    }
    return .value(0)
}

extension Fsync: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try synchronise(file, dataOnly: false, caller, &context)
    }
}

extension Fdatasync: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try synchronise(file, dataOnly: true, caller, &context)
    }
}

extension Sync: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        synchroniseEverything(&context)
        return .value(0)
    }
}

extension Flock: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let file = try lookUp(file, .CAP_FLOCK, caller, &context)
        var failure: Failure? = nil
        do throws(Failure) {
            if let lock {
                try file.setLock(lock, doNotWait: doNotWait, &context)
            } else {
                // Stock looks at what the file is first.
                var vnode: Use<Vnode>? = file.vnodeUse()
                var isVnode = false
                switch vnode {
                case .some: isVnode = true
                case .none: break
                }
                vnode.take()?.end(&context)
                throw .errno(isVnode ? .EBADF : .EOPNOTSUPP)
            }
        } catch {
            failure = error
        }
        file.end(&context)
        if let failure { throw failure }
        return .value(0)
    }
}

extension Pipe2: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let limit = caller.file.mostDescriptors
        var made: PipeFiles
        do throws(Errno) {
            made = try makePipe(mode, caller.file, &context)
        } catch {
            throw .errno(error)
        }
        let second: Use<File> = made.second
        let first: Use<File> = made.first
        var numbers = InlineArray<2, Int32>(repeating: -1)
        do throws(Errno) {
            numbers[0] = try caller.file.files.object.enter(first, flags, limit: limit, &context).rawValue
        } catch {
            second.end(&context)
            throw .errno(error)
        }
        do throws(Errno) {
            numbers[1] = try caller.file.files.object.enter(second, flags, limit: limit, &context).rawValue
            try send(numbers.span.bytes, to: descriptors.rawValue, caller, &context)
        } catch {
            // Stock closes what the program cannot learn of. Another thread may have closed
            // one already, and the other is closed all the same.
            for number in [numbers[0], numbers[1]] as InlineArray<2, Int32> where number >= 0 {
                do throws(Errno) { try caller.file.files.object.close(Descriptor(number), &context) } catch {}
            }
            throw .errno(error)
        }
        return .value(0)
    }
}

// MARK: copy_file_range

private func position(
    _ pointer: UserInOut, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) -> CopyPosition {
    if pointer.rawValue == 0 { return .file }
    let value = try caller.space.object.read(Int64.self, UserInput(truncatingIfNeeded: pointer.rawValue), &context)
    return .at(value)
}

private func report(
    _ position: CopyPosition, to pointer: UserInOut, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    if case .at(let value) = position {
        try copyOut(Int(value), to: UserOutput(truncatingIfNeeded: pointer.rawValue), of: caller, &context)
    }
}

extension CopyFileRange: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        var from = try or { () throws(Errno) in try position(sourcePosition, caller, &context) }
        var to = try or { () throws(Errno) in try position(targetPosition, caller, &context) }
        var sourceRights = CapabilityRights.CAP_READ, targetRights = CapabilityRights.CAP_WRITE
        if sourcePosition.rawValue != 0 { sourceRights = .CAP_PREAD }
        if targetPosition.rawValue != 0 { targetRights = .CAP_PWRITE }
        let input = try lookUp(source, sourceRights, caller, &context)
        var moved = 0
        var failure: Failure? = nil
        do throws(Failure) {
            let output = try lookUp(target, targetRights, caller, &context)
            do throws(Failure) {
                moved = try copyRange(from: input, &from, to: output, &to, count: count, caller.file, &context)
            } catch {
                failure = error
            }
            output.end(&context)
        } catch {
            failure = error
        }
        input.end(&context)
        if let failure { throw failure }
        try or { () throws(Errno) in
            try report(from, to: sourcePosition, caller, &context)
            try report(to, to: targetPosition, caller, &context)
        }
        return .value(UInt(moved))
    }
}
