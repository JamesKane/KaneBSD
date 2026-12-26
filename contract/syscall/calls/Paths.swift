// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Terminal
import Vfs

// The calls that take a path. Each is stock's `kern_...` of `vfs_syscalls.c`: what is
// copied in, the descriptor, the walk, and then the change.

// MARK: open

/// Stock's `flags_to_rights`, and `CAP_LOOKUP`.
private func rights(of request: OpenRequest) -> CapabilityRights {
    var needed = CapabilityRights.CAP_LOOKUP
    if request.mode.contains(.run) {
        needed.merge(.CAP_FEXECVE)
    } else {
        if request.mode.contains(.read) { needed.merge(.CAP_READ) }
        if request.mode.contains(.write) {
            needed.merge(.CAP_WRITE)
            if !request.mode.contains(.append) && !request.options.contains(.truncate) { needed.merge(.CAP_SEEK) }
        }
    }
    if request.options.contains(.create) { needed.merge(.CAP_CREATE) }
    if request.options.contains(.truncate) { needed.merge(.CAP_FTRUNCATE) }
    if request.mode.contains(.synchronise) || request.mode.contains(.synchroniseData) { needed.merge(.CAP_FSYNC) }
    if request.lock != .none { needed.merge(.CAP_FLOCK) }
    return needed
}

/// `open` and `openat`.
@inline(never) private func open(
    _ request: OpenRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    let path = try copyPath(request.at.path, caller, &context)
    var walking = WalkOptions.none
    if request.options.contains(.beneath) { walking = .beneath }
    if request.options.contains(.emptyPath) { walking = walking | .emptyPath }
    var from = try start(of: request.at, path, rights(of: request), &walking, caller, &context)
    var options = request.options
    if walking.contains(.beneath) { options = options | .beneath }
    // With a lock the file is cut once the lock is had.
    let cutsLater = request.lock != .none && options.contains(.truncate) && request.mode.contains(.write)
    if cutsLater { options.remove(.truncate) }
    var opened: OpenResult
    do throws(Failure) {
        opened = try path.withBytes { (bytes) throws(Failure) -> OpenResult in
            try openPath(from: from.directory, bytes, request.mode, options,
                         creationMode: request.creationMode, caller.file, &context)
        }
    } catch {
        from.end(&context)
        throw error
    }
    from.directory.take()?.end(&context)
    switch consume opened {
    case .descriptor(let again):
        let new = try or { () throws(Errno) in
            try caller.file.files.object.duplicate(forOpen: again, request.mode, request.descriptorFlags,
                                                   limit: caller.file.mostDescriptors, &context)
        }
        return .value(UInt(truncatingIfNeeded: new.rawValue))
    case .file(let file):
        do throws(Failure) {
            try lockOpened(file, request, cuts: cutsLater, caller, &context)
        } catch {
            file.end(&context)
            throw error
        }
        do throws(Errno) {
            var flags = request.descriptorFlags
            if from.keepsBeneath { flags = flags | .resolveBeneath }
            let new = try enterOpened(file, flags, as: from.limit.take(), caller, &context)
            return .value(UInt(truncatingIfNeeded: new.rawValue))
        } catch {
            throw .errno(error)
        }
    }
}

/// The new descriptor of a file. From a directory that allows less than everything it never
/// allows more than the directory's.
private func enterOpened(
    _ file: consuming Use<File>, _ flags: DescriptorFlags, as allowed: consuming Allowances?, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) -> Descriptor {
    let limit = caller.file.mostDescriptors
    guard let allowed else {
        return try caller.file.files.object.enter(file, flags, limit: limit, &context)
    }
    return try caller.file.files.object.enter(file, flags, as: allowed, limit: limit, &context)
}

/// `O_SHLOCK` and `O_EXLOCK`.
private func lockOpened(
    _ file: borrowing Use<File>, _ request: OpenRequest, cuts: Bool, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) {
    if request.lock == .none { return }
    try file.setLock(request.lock, doNotWait: request.mode.contains(.doNotWait), &context)
    if cuts { try file.setSize(0, caller.file, &context) }
}

extension Open: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try open(request, caller, &context)
    }
}

extension Openat: SystemCall {
    static var restarts: Bool { true }
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try open(request, caller, &context)
    }
}

// MARK: Looking

extension Fstatat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let path = try copyPath(at.path, caller, &context)
        // An empty path means the file itself, which may be on no vnode.
        if path.isEmpty && options.contains(.emptyPath) && at.directory != PathAt.workingDirectory {
            try writeStatusOfDescriptor(at.directory, to: status, caller, &context)
            return .value(0)
        }
        var walking = options
        var from = try start(of: at, path, .CAP_FSTAT, &walking, caller, &context)
        var failure: Failure? = nil
        do throws(Failure) {
            let found = try find(from, path, walking, caller, &context)
            var made: FileStatus? = nil
            var isRoot = false
            do throws(Failure) {
                made = try statusOf(found, &context)
                isRoot = isMountRoot(found)
            } catch {
                failure = error
            }
            found.end(&context)
            if let made {
                try or { () throws(Errno) in
                    try writeStatus(made, isMountRoot: isRoot, to: status, caller, &context)
                }
            }
        } catch {
            failure = error
        }
        from.end(&context)
        if let failure { throw failure }
        return .value(0)
    }
}

/// `access`, `eaccess` and `faccessat`: without `AT_EACCESS` the real identities are used, on
/// the way too.
@inline(never) private func access(
    _ request: AccessRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    var real: Ref<Credential>? = nil
    if !request.isEffective {
        do throws(Errno) {
            if let made = try caller.file.credential.object.actingAsReal() {
                guard let held = Ref(made) else { throw .ENOMEM }
                real = consume held
            }
        } catch {
            throw .errno(error)
        }
    }
    let credential = real?.share() ?? caller.file.credential.share()
    let asked = FileCaller(credential, caller.file.limits.share(), caller.file.files.share(),
                           caller.file.directories.share())
    var failure: Failure? = nil
    do throws(Failure) {
        try walkAndCheck(request, asked, caller, &context)
    } catch {
        failure = error
    }
    asked.end(&context)
    if let failure { throw failure }
    return .value(0)
}

@inline(never) private func walkAndCheck(
    _ request: AccessRequest, _ asked: borrowing FileCaller, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) {
    let path = try copyPath(request.at.path, caller, &context)
    var walking = request.options
    var from = try start(of: request.at, path, .CAP_FSTAT, &walking, caller, &context)
    var wanted = AccessMode.none
    if request.wanted & 4 != 0 { wanted = wanted | .read }
    if request.wanted & 2 != 0 { wanted = wanted | .write }
    if request.wanted & 1 != 0 { wanted = wanted | .execute }
    var failure: Failure? = nil
    do throws(Failure) {
        let found = try path.withBytes { (bytes) throws(Failure) -> Use<Vnode> in
            try walk(from: from.directory, bytes, walking, asked, &context)
        }
        do throws(Failure) {
            try checkVnodeAccess(found, wanted, asked.credential.object, &context)
        } catch {
            failure = error
        }
        found.end(&context)
    } catch {
        failure = error
    }
    from.end(&context)
    if let failure { throw failure }
}

extension Access: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try access(request, caller, &context)
    }
}

extension Eaccess: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try access(request, caller, &context)
    }
}

extension Faccessat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try access(request, caller, &context)
    }
}

/// `readlink` and `readlinkat`: as much of the text as there is room for, without a zero.
@inline(never) private func readlink(
    _ request: ReadlinkRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    var moved = 0
    try withFile(request.at, .CAP_LOOKUP, .noFollow | .emptyPath,
                 caller, &context) { (vnode, context) throws(Failure) in
        var text = try or { () throws(Errno) in try makePathRoom() }
        var elements = text[0].mutableSpan
        var all = elements.mutableBytes
        var into = all._mutatingExtracting(0..<min(request.count, 1024))
        moved = try readLinkText(vnode, &into, &context)
        try or { () throws(Errno) in
            try send(text[0].span.bytes.extracting(0..<moved), to: request.buffer.rawValue, caller, &context)
        }
    }
    return .value(UInt(moved))
}

extension Readlink: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try readlink(request, caller, &context)
    }
}

extension Readlinkat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try readlink(request, caller, &context)
    }
}

// MARK: Where the process stands

/// Stock's `change_dir`: a directory that may be searched.
func checkDirectory(
    _ vnode: borrowing Use<Vnode>, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) {
    if vnode.object.kind != .directory { throw .errno(.ENOTDIR) }
    try checkVnodeAccess(vnode, .execute, caller.file.credential.object, &context)
}

extension Chdir: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withFile(at, .CAP_LOOKUP, .none, caller, &context) { (vnode, context) throws(Failure) in
            try checkDirectory(vnode, caller, &context)
            caller.file.directories.object.setCurrent(vnode.share(), &context)
        }
        return .value(0)
    }
}

/// Stock's `kern_chroot`: the privilege, the directory, and then no open directory for who
/// is in a `chroot` already (`kern.chroot_allow_open_directories` is 1).
func changeRoot(
    _ vnode: borrowing Use<Vnode>, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) {
    try or { () throws(Errno) in
        _ = try authorize(.privilege(.PRIV_VFS_CHROOT), caller.file.credential.object, on: TheSystem())
    }
    try checkDirectory(vnode, caller, &context)
    // Inside, when the root is not that of the whole system.
    let old = caller.file.directories.object.root(&context)
    var isInside = !isMountRoot(old)
    if let first = mount(at: 0, &context), first.address != old.object.mount.address { isInside = true }
    old.end(&context)
    if isInside && caller.file.files.object.holdsDirectory(&context) { throw .errno(.EPERM) }
    caller.file.directories.object.setRoot(vnode.share(), &context)
}

extension Chroot: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withFile(at, .CAP_LOOKUP, .none, caller, &context) { (vnode, context) throws(Failure) in
            try changeRoot(vnode, caller, &context)
        }
        return .value(0)
    }
}

extension Getcwd: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let path = try currentPath(caller.file, &context)
        let wanted = count, to = buffer.rawValue
        try path.withBytes { (bytes) throws(Failure) in
            if bytes.byteCount + 1 > wanted { throw .errno(.ENOMEM) }
            try or { () throws(Errno) in
                try send(bytes, to: to, caller, &context)
                let zero = InlineArray<1, UInt8>(repeating: 0)
                try send(zero.span.bytes, to: to &+ UInt(bytes.byteCount), caller, &context)
            }
        }
        return .value(0)
    }
}

// MARK: Making names

@inline(never) private func makeDirectory(
    _ request: MakeDirectory, isFifo: Bool, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    let path = try copyPath(request.at.path, caller, &context)
    var walking = WalkOptions.none
    var from = try start(of: request.at, path, isFifo ? .CAP_MKFIFOAT : .CAP_MKDIRAT, &walking, caller, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        let made = try path.withBytes { (bytes) throws(Failure) -> Use<Vnode> in
            if isFifo {
                return try createNode(.fifo, from: from.directory, bytes, mode: request.mode, caller.file, &context)
            }
            return try createDirectory(from: from.directory, bytes, mode: request.mode, caller.file, &context)
        }
        made.end(&context)
    } catch {
        failure = error
    }
    from.end(&context)
    if let failure { throw failure }
    return .value(0)
}

extension Mkdir: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try makeDirectory(request, isFifo: false, caller, &context)
    }
}

extension Mkdirat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try makeDirectory(request, isFifo: false, caller, &context)
    }
}

extension Mkfifo: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try makeDirectory(request, isFifo: true, caller, &context)
    }
}

extension Mkfifoat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try makeDirectory(request, isFifo: true, caller, &context)
    }
}

extension Mknodat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        if kind == .fifo {
            return try makeDirectory(MakeDirectory(at, UInt(mode)), isFifo: true, caller, &context)
        }
        // Stock asks for the privilege before the path is read.
        let privilege: Privilege = kind == .whiteout ? .PRIV_VFS_MKNOD_WHT : .PRIV_VFS_MKNOD_DEV
        try or { () throws(Errno) in
            _ = try authorize(.privilege(privilege), caller.file.credential.object, on: TheSystem())
        }
        if kind != .character {
            log("syscall: mknodat: block devices and whiteouts are not built")
            throw .errno(.EOPNOTSUPP)
        }
        let path = try copyPath(at.path, caller, &context)
        var walking = WalkOptions.none
        var from = try start(of: at, path, .CAP_MKNODAT, &walking, caller, &context)
        var failure: Failure? = nil
        let number = device, bits = mode
        do throws(Failure) {
            let made = try path.withBytes { (bytes) throws(Failure) -> Use<Vnode> in
                try createNode(.characterDevice(number), from: from.directory, bytes, mode: bits, caller.file, &context)
            }
            made.end(&context)
        } catch {
            failure = error
        }
        from.end(&context)
        if let failure { throw failure }
        return .value(0)
    }
}

// MARK: Removing names

/// `rmdir`, `unlink`, `unlinkat` and `funlinkat`.
@inline(never) private func remove(
    _ request: UnlinkRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    var expected: Use<Vnode>? = nil
    var failure: Failure? = nil
    do throws(Failure) {
        // Stock looks at the descriptor of the file before the path.
        if let file = request.file {
            try withVnode(of: file, .none, caller, &context) { (vnode, _) throws(Failure) in expected = vnode.share() }
        }
        let path = try copyPath(request.at.path, caller, &context)
        var walking = request.isBeneath ? WalkOptions.beneath : .none
        var from = try start(of: request.at, path, .CAP_UNLINKAT, &walking, caller, &context)
        do throws(Failure) {
            try path.withBytes { (bytes) throws(Failure) in
                if request.isDirectory {
                    try removeDirectory(from: from.directory, bytes, walking, expecting: expected, caller.file, &context)
                } else {
                    try unlink(from: from.directory, bytes, walking, expecting: expected, caller.file, &context)
                }
            }
        } catch {
            failure = error
        }
        from.end(&context)
    } catch {
        failure = error
    }
    expected.take()?.end(&context)
    if let failure { throw failure }
    return .value(0)
}

extension Rmdir: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try remove(try or { () throws(Errno) in try UnlinkRequest(at, 0x800, file: nil) }, caller, &context)
    }
}

extension Unlink: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try remove(try or { () throws(Errno) in try UnlinkRequest(at, 0, file: nil) }, caller, &context)
    }
}

extension Unlinkat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try remove(request, caller, &context)
    }
}

extension Funlinkat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try remove(request, caller, &context)
    }
}

// MARK: Two names

@inline(never) private func link(
    _ request: LinkRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    let source = try copyPath(request.source.path, caller, &context)
    var sourceWalk = WalkOptions.none
    if request.options.contains(.emptyPath) { sourceWalk = .emptyPath }
    if request.options.contains(.beneath) { sourceWalk = sourceWalk | .beneath }
    var from = try start(of: request.source, source, .CAP_LINKAT_SOURCE, &sourceWalk, caller, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        let target = try copyPath(request.target.path, caller, &context)
        var targetWalk = WalkOptions.none
        if request.options.contains(.beneath) { targetWalk = .beneath }
        var to = try start(of: request.target, target, .CAP_LINKAT_TARGET, &targetWalk, caller, &context)
        var options = request.options
        if sourceWalk.contains(.beneath) || targetWalk.contains(.beneath) { options = options | .beneath }
        do throws(Failure) {
            try source.withBytes { (one) throws(Failure) in
                try target.withBytes { (other) throws(Failure) in
                    try createLink(from: from.directory, one, to: to.directory, other, options, caller.file, &context)
                }
            }
        } catch {
            failure = error
        }
        to.end(&context)
    } catch {
        failure = error
    }
    from.end(&context)
    if let failure { throw failure }
    return .value(0)
}

extension Link: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try link(request, caller, &context)
    }
}

extension Linkat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try link(request, caller, &context)
    }
}

@inline(never) private func symlink(
    _ request: SymlinkRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    let text = try copyPath(request.text, caller, &context)
    let path = try copyPath(request.at.path, caller, &context)
    var walking = WalkOptions.none
    var from = try start(of: request.at, path, .CAP_SYMLINKAT, &walking, caller, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        let made = try text.withBytes { (target) throws(Failure) -> Use<Vnode> in
            try path.withBytes { (bytes) throws(Failure) -> Use<Vnode> in
                try createSymbolicLink(to: target, from: from.directory, bytes, caller.file, &context)
            }
        }
        made.end(&context)
    } catch {
        failure = error
    }
    from.end(&context)
    if let failure { throw failure }
    return .value(0)
}

extension Symlink: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try symlink(request, caller, &context)
    }
}

extension Symlinkat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try symlink(request, caller, &context)
    }
}

@inline(never) private func renameNames(
    _ request: RenameRequest, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    if request.exchange {
        log("syscall: renameat2: AT_RENAME_EXCHANGE is not built")
        throw .errno(.EOPNOTSUPP)
    }
    let source = try copyPath(request.source.path, caller, &context)
    var sourceWalk = WalkOptions.none
    var from = try start(of: request.source, source, .CAP_RENAMEAT_SOURCE, &sourceWalk, caller, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        let target = try copyPath(request.target.path, caller, &context)
        var targetWalk = WalkOptions.none
        var to = try start(of: request.target, target, .CAP_RENAMEAT_TARGET, &targetWalk, caller, &context)
        var options = request.noReplace ? RenameOptions.noReplace : .none
        if from.keepsBeneath || to.keepsBeneath { options = options | .filesOnly }
        do throws(Failure) {
            try source.withBytes { (one) throws(Failure) in
                try target.withBytes { (other) throws(Failure) in
                    try rename(from: from.directory, one, to: to.directory, other, options, caller.file, &context)
                }
            }
        } catch {
            failure = error
        }
        to.end(&context)
    } catch {
        failure = error
    }
    from.end(&context)
    if let failure { throw failure }
    return .value(0)
}

extension Rename: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try renameNames(request, caller, &context)
    }
}

extension Renameat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try renameNames(request, caller, &context)
    }
}

extension Renameat2: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try renameNames(request, caller, &context)
    }
}

// MARK: revoke

extension Revoke: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withFile(at, .CAP_LOOKUP, .none, caller, &context) { (vnode, context) throws(Failure) in
            if vnode.object.kind != .characterDevice { throw .errno(.EINVAL) }
            let owner = try statusOf(vnode, &context).owner
            if caller.file.credential.object.user != owner {
                try or { () throws(Errno) in
                    _ = try authorize(.privilege(.PRIV_VFS_ADMIN), caller.file.credential.object, on: TheSystem())
                }
            }
            // Only a terminal has something to hang up.
            if let number = try terminalNumber(of: vnode, &context), let tty = terminal(numbered: number, &context) {
                tty.object.revoke(&context)
            }
        }
        return .value(0)
    }
}
