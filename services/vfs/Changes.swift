// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// The changes of one directory (docs/lld/vnode-layer.md, Along a path): each walks to it,
// enters the write section, locks it, looks the name up there and changes it. The errors and
// their order are those of FreeBSD's `vfs_syscalls.c` and `ufs_lookup.c`.

/// What `mknod` and its sisters make.
public enum NodeType: Equatable, Sendable {
    case fifo, socket
    /// The device number.
    case characterDevice(UInt64)
}

/// What `linkat` says about its source.
public struct LinkOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `AT_SYMLINK_FOLLOW`
    public static var followSource: LinkOptions { LinkOptions(rawValue: 1) }
    /// `AT_EMPTY_PATH`: an empty source path is the source's descriptor.
    public static var emptyPath: LinkOptions { LinkOptions(rawValue: 2) }
    /// `AT_RESOLVE_BENEATH`, for both paths.
    public static var beneath: LinkOptions { LinkOptions(rawValue: 4) }
}

/// What `open` with `O_CREAT` says.
public struct CreateOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `O_EXCL`
    public static var exclusive: CreateOptions { CreateOptions(rawValue: 1) }
    /// `O_NOFOLLOW`: `EMLINK` for a link that is there.
    public static var noFollow: CreateOptions { CreateOptions(rawValue: 2) }
    /// `O_RESOLVE_BENEATH`
    public static var beneath: CreateOptions { CreateOptions(rawValue: 4) }
}

/// The file that `open` with `O_CREAT` came to. Opening it, with the checks of permission
/// that belong to that, is the caller's.
public struct Opened: ~Copyable {
    public var file: Use<Vnode>
    /// Made by this call: it is not asked whether it may be opened, and not truncated.
    public let isNew: Bool
    init(_ file: consuming Use<Vnode>, isNew: Bool) {
        self.file = file
        self.isNew = isNew
    }
    /// The file's use.
    public consuming func take() -> Use<Vnode> { file }
}

private var setGroupId: UInt16 { 0o2000 }
private var stickyBit: UInt16 { 0o1000 }

/// What a new entry of a directory is.
private enum Entry {
    case node(VnodeKind, device: UInt64, mode: UInt16)
    case link(mode: UInt16)
}

extension VnodeTree {
    /// With the directory locked, and the name not there: make it.
    fileprivate borrowing func makeEntry(
        _ entry: Entry, _ text: RawSpan, _ directory: inout LockedVnode, at place: consuming Place,
        _ context: inout Sleepable
    ) throws(Refusal) -> Use<Vnode> {
        let above = try directory.attributes(dead: .ENOTDIR).fileAttributes
        let token = try writing(directory, &context)
        switch entry {
        case .node(let kind, let device, var mode):
            // Only a member of the group may give it to a file.
            if mode & setGroupId != 0 && !credential.object.isMember(of: above.group)
                && !credential.object.mayUse(.PRIV_VFS_SETGID) {
                mode &= ~setGroupId
            }
            var new = NewNode(kind, mode: mode, owner: credential.object.user, group: above.group)
            new.device = device
            return try directory.create(names[0].name, at: place, new, token, &context)
        case .link(let mode):
            let new = NewNode(.link, mode: mode, owner: credential.object.user, group: above.group)
            return try directory.makeLink(names[0].name, at: place, new, text: text, token, &context)
        }
    }
}

/// A new name that must not be there: `mkdir`, `mknod`, `mkfifo`, `symlink` and the like.
private func createEntry(
    _ entry: Entry, _ text: RawSpan, from descriptor: borrowing Use<Vnode>?, _ path: RawSpan,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    let isDirectory = if case .node(.directory, _, _) = entry { true } else { false }
    var made: Use<Vnode>? = nil
    try retrying(&context) { (context) throws(Refusal) in
        try withWalk(descriptor, path, .none, caller, .create, &context) { (walker, walked, context) throws(Refusal) in
            switch consume walked {
            case .name(let directory):
                do throws(Refusal) {
                    try directory.object.mount.object.changing(&context) { (context) throws(Refusal) in
                        try directory.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                            var places = VnodePlaces()
                            if try walker.tree.find(.first, for: .create, in: &locked, &places, &context) != nil {
                                throw .errno(.EEXIST)
                            }
                            try walker.tree.mayChange(locked, &context)
                            if walker.tree.firstHasSlash && !isDirectory { throw .errno(.ENOENT) }
                            made = try walker.tree.makeEntry(entry, text, &locked, at: places.first.take()!, &context)
                            walker.tree.settle(&locked, &context)
                        }
                    }
                } catch {
                    directory.end(&context)
                    throw error
                }
                directory.end(&context)
            case .dot(let node):
                node.end(&context)
                throw .errno(.EEXIST)
            case .file(let node):
                node.end(&context)
                panic("a walk for a change ends in a file")
            }
        }
    }
    return made.take()!
}

/// `mkdir`. `creationMask` is taken off the mode's nine bits.
public func createDirectory(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, mode: UInt16, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    let mask = caller.directories.object.creationMask(&context)
    let entry = Entry.node(.directory, device: 0, mode: mode & 0o777 & ~mask)
    return try createEntry(entry, RawSpan(), from: descriptor, path, caller, &context)
}

/// `mknod`, `mkfifo` and what `bind` makes. A device's file needs a privilege.
public func createNode(
    _ type: NodeType, from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, mode: UInt16,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    let mask = caller.directories.object.creationMask(&context)
    let bits = mode & 0o7777 & ~mask
    let entry: Entry
    switch type {
    case .fifo: entry = .node(.fifo, device: 0, mode: bits)
    case .socket: entry = .node(.socket, device: 0, mode: bits)
    case .characterDevice(let device):
        do throws(Errno) {
            _ = try authorize(.privilege(.PRIV_VFS_MKNOD_DEV), caller.credential.object, on: TheSystem())
        } catch {
            throw .errno(error)
        }
        // Stock's `VNOVAL`.
        if device == .max { throw .errno(.EINVAL) }
        entry = .node(.characterDevice, device: device, mode: bits)
    }
    return try createEntry(entry, RawSpan(), from: descriptor, path, caller, &context)
}

/// `symlink`. The text is taken as it is, and may be empty.
public func createSymbolicLink(
    to text: RawSpan, from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    if text.byteCount >= longestPath { throw .errno(.ENAMETOOLONG) }
    let mask = caller.directories.object.creationMask(&context)
    return try createEntry(.link(mode: 0o777 & ~mask), text, from: descriptor, path, caller, &context)
}

/// `link`: another name for a file.
public func createLink(
    from sourceDescriptor: borrowing Use<Vnode>?, _ sourcePath: RawSpan, to descriptor: borrowing Use<Vnode>?,
    _ path: RawSpan, _ options: LinkOptions = .none, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    var sourceOptions = options.contains(.followSource) ? WalkOptions.none : WalkOptions.noFollow
    if options.contains(.emptyPath) { sourceOptions = sourceOptions | .emptyPath }
    var targetOptions = WalkOptions.none
    if options.contains(.beneath) {
        sourceOptions = sourceOptions | .beneath
        targetOptions = .beneath
    }
    // Stock asks for the privilege of opening a file by its handle.
    if options.contains(.emptyPath) && sourcePath.byteCount == 0 {
        do throws(Errno) {
            _ = try authorize(.privilege(.PRIV_VFS_FHOPEN), caller.credential.object, on: TheSystem())
        } catch {
            throw .errno(error)
        }
    }
    let source = try walk(from: sourceDescriptor, sourcePath, sourceOptions, caller, &context)
    do throws(Failure) {
        // A directory cannot be linked, and its kind never changes.
        if source.object.kind == .directory { throw .errno(.EPERM) }
        try linkName(source, to: descriptor, path, targetOptions, caller, &context)
    } catch {
        source.end(&context)
        throw error
    }
    source.end(&context)
}

private func linkName(
    _ source: borrowing Use<Vnode>, to descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ options: WalkOptions,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    try retrying(&context) { (context) throws(Refusal) in
        try withWalk(descriptor, path, options, caller, .create, &context) { (walker, walked, context) throws(Refusal) in
            switch consume walked {
            case .name(let directory):
                do throws(Refusal) {
                    try directory.object.mount.object.changing(&context) { (context) throws(Refusal) in
                        try directory.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                            var places = VnodePlaces()
                            if try walker.tree.find(.first, for: .create, in: &locked, &places, &context) != nil {
                                throw .errno(.EEXIST)
                            }
                            try walker.tree.mayChange(locked, &context)
                            if walker.tree.firstHasSlash { throw .errno(.ENOENT) }
                            if source.object.mount.address != directory.object.mount.address { throw .errno(.EXDEV) }
                            // The directory, and then the file, which is no directory.
                            try source.object.withExclusive(&context) { (file, context) throws(Refusal) in
                                let token = try walker.tree.writing(locked, &context)
                                try locked.link(walker.tree.names[0].name, at: places.first.take()!, &file, token, &context)
                            }
                            walker.tree.settle(&locked, &context)
                        }
                    }
                } catch {
                    directory.end(&context)
                    throw error
                }
                directory.end(&context)
            case .dot(let node):
                node.end(&context)
                throw .errno(.EEXIST)
            case .file(let node):
                node.end(&context)
                panic("a walk for a change ends in a file")
            }
        }
    }
}

private func removeEntry(
    _ kind: RemoveKind, from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ options: WalkOptions,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    try retrying(&context) { (context) throws(Refusal) in
        try withWalk(descriptor, path, options, caller, .remove, &context) { (walker, walked, context) throws(Refusal) in
            switch consume walked {
            case .name(let directory):
                // Ended outside the write section, so that a file without a name goes now.
                var file: Use<Vnode>? = nil
                var places = VnodePlaces()
                var failure: Refusal? = nil
                do throws(Refusal) {
                    try directory.object.mount.object.changing(&context) { (context) throws(Refusal) in
                        try walker.tree.removeName(kind, from: directory, &places, &file, &context)
                    }
                } catch {
                    failure = error
                }
                file.take()?.end(&context)
                directory.end(&context)
                if let failure { throw failure }
            case .dot(let node):
                node.end(&context)
                panic("a walk for a removal ends in no name")
            case .file(let node):
                node.end(&context)
                panic("a walk for a removal ends in no name")
            }
        }
    }
}

/// `unlink`.
public func unlink(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ options: WalkOptions = .none,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    do throws(Failure) {
        try removeEntry(.file, from: descriptor, path, options, caller, &context)
    } catch {
        // `.` and `..` are `EPERM` here, as on stock.
        if error == .errno(.EINVAL) && endsInDot(path) { throw .errno(.EPERM) }
        throw error
    }
}

private func endsInDot(_ path: RawSpan) -> Bool {
    var end = path.byteCount
    while end > 0 && path.byte(end - 1) == 0x2f { end -= 1 }
    var start = end
    while start > 0 && path.byte(start - 1) != 0x2f { start -= 1 }
    let count = end - start
    return count >= 1 && count <= 2 && path.byte(start) == 0x2e && path.byte(end - 1) == 0x2e
}

/// `rmdir`.
public func removeDirectory(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ options: WalkOptions = .none,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    try removeEntry(.directory, from: descriptor, path, options, caller, &context)
}

/// `open` with `O_CREAT`: the file that the path names, made if it is not there. What is
/// looked at and made is under one hold of the directory's lock, so `exclusive` holds.
public func openOrCreate(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, mode: UInt16, _ options: CreateOptions = .none,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Opened {
    let mask = caller.directories.object.creationMask(&context)
    let entry = Entry.node(.file, device: 0, mode: mode & 0o7777 & ~mask & ~stickyBit)
    var walkOptions = WalkOptions.none
    if options.contains(.beneath) { walkOptions = .beneath }
    var opened: Opened? = nil
    try retrying(&context) { (context) throws(Refusal) in
        try withWalk(descriptor, path, walkOptions, caller, .create, &context) {
            (walker, first, context) throws(Refusal) in
            var walked: Walked? = consume first
            // Once more for every link that the last name is.
            while let now = walked.take() {
                switch consume now {
                case .name(let directory):
                    var file: Use<Vnode>? = nil
                    var isNew = false
                    do throws(Refusal) {
                        try directory.object.mount.object.changing(&context) { (context) throws(Refusal) in
                            try directory.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                                var places = VnodePlaces()
                                if let id = try walker.tree.find(.first, for: .create, in: &locked, &places, &context) {
                                    file = try walker.tree.vnode(id, near: directory, &context)
                                } else {
                                    try walker.tree.mayChange(locked, &context)
                                    if walker.tree.firstHasSlash { throw .errno(.ENOENT) }
                                    file = try walker.tree.makeEntry(entry, RawSpan(), &locked, at: places.first.take()!,
                                                                     &context)
                                    isNew = true
                                    walker.tree.settle(&locked, &context)
                                }
                            }
                        }
                    } catch {
                        directory.end(&context)
                        throw error
                    }
                    let found = file.take()!
                    if isNew {
                        directory.end(&context)
                        opened = Opened(found, isNew: true)
                        continue
                    }
                    if walker.tree.firstHasSlash && found.object.kind != .directory {
                        found.end(&context)
                        directory.end(&context)
                        throw .errno(.ENOTDIR)
                    }
                    if options.contains(.exclusive) {
                        found.end(&context)
                        directory.end(&context)
                        throw .errno(.EEXIST)
                    }
                    if found.object.kind == .link {
                        if options.contains(.noFollow) {
                            found.end(&context)
                            directory.end(&context)
                            throw .errno(.EMLINK)
                        }
                        walker.current = consume directory
                        try walker.follow(found, &context)
                        walked = try walker.run(.create, &context)
                        continue
                    }
                    directory.end(&context)
                    if found.object.kind == .directory {
                        found.end(&context)
                        throw .errno(.EISDIR)
                    }
                    opened = Opened(found, isNew: false)
                case .dot(let node):
                    node.end(&context)
                    throw .errno(options.contains(.exclusive) ? .EEXIST : .EISDIR)
                case .file(let node):
                    node.end(&context)
                    panic("a walk for a change ends in a file")
                }
            }
        }
    }
    return opened.take()!
}
