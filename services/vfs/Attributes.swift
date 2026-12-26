// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// The changes of a file's status, and the questions about it, that need no walk of their own:
// `chmod`, `chown`, `chflags`, the times, `access`, `fsync`, `truncate` and `pathconf`. Who
// may, and what a change does to the set-ID bits, is stock's `tmpfs_setattr` and its callees.

/// The time that files are stamped with: since boot, as the kernel has no clock of the day yet.
public func fileTimeNow() -> Timestamp {
    let nanoseconds = now().nanoseconds
    return Timestamp(seconds: Int64(nanoseconds / 1_000_000_000), nanoseconds: UInt32(nanoseconds % 1_000_000_000))
}

/// What a `chmod`, `chown`, `chflags` or `utimensat` asks for.
public enum StatusRequest: BitwiseCopyable, Sendable {
    /// The twelve bits.
    case mode(UInt16)
    /// Nil: stock's -1, which keeps what there is.
    case owner(UInt32?, group: UInt32?)
    case flags(UInt32)
    /// Nil: not changed. `isNow`: both are the time of the call, which whoever may write the
    /// file may do.
    case times(accessed: Timestamp?, modified: Timestamp?, isNow: Bool)
}

private var stickyBit: UInt16 { 0o1000 }
private var setGroupBit: UInt16 { 0o2000 }
private var setIdBits: UInt16 { 0o6000 }
/// Stock's `SF_SETTABLE`, and the system flags that lock a file.
private var systemFlags: UInt32 { 0xffff_0000 }
private var lockingFlags: UInt32 { 0x0002_0000 | 0x0004_0000 | 0x0010_0000 }

/// The change that the request comes to, after what stock asks of the caller. Nil: nothing
/// is to be done, as for `chown(-1, -1)`.
private func change(
    _ request: StatusRequest, of locked: borrowing LockedVnode, _ credential: borrowing Credential,
    _ context: inout Sleepable
) throws(Refusal) -> StatusChange? {
    let attributes = try locked.attributes()
    let file = attributes.fileAttributes
    var made = StatusChange()
    switch request {
    case .mode(let mode):
        _ = try refusing { () throws(Errno) in try authorize(.access(.administer), credential, on: attributes) }
        if !file.isDirectory && mode & stickyBit != 0 && !credential.mayUse(.PRIV_VFS_STICKYFILE) {
            throw .errno(.EFTYPE)
        }
        if mode & setGroupBit != 0 && !credential.isMember(of: file.group) && !credential.mayUse(.PRIV_VFS_SETGID) {
            throw .errno(.EPERM)
        }
        made.mode = mode & 0o7777
    case .owner(let owner, let group):
        if owner == nil && group == nil { return nil }
        _ = try refusing { () throws(Errno) in try authorize(.access(.administer), credential, on: attributes) }
        let newOwner = owner ?? file.owner, newGroup = group ?? file.group
        if (newOwner != file.owner || (newGroup != file.group && !credential.isMember(of: newGroup)))
            && !credential.mayUse(.PRIV_VFS_CHOWN) {
            throw .errno(.EPERM)
        }
        made.owner = newOwner
        made.group = newGroup
        if file.mode & setIdBits != 0 && (newOwner != file.owner || newGroup != file.group)
            && !credential.mayUse(.PRIV_VFS_RETAINSUGID) {
            made.mode = file.mode & ~setIdBits
        }
    case .flags(let flags):
        _ = try refusing { () throws(Errno) in try authorize(.access(.administer), credential, on: attributes) }
        if !credential.mayUse(.PRIV_VFS_SYSFLAGS) {
            let old = try locked.status(&context).flags
            if old & lockingFlags != 0 || (old ^ flags) & systemFlags != 0 { throw .errno(.EPERM) }
        }
        made.flags = flags
    case .times(let accessed, let modified, let isNow):
        do throws(Errno) {
            _ = try authorize(.access(.administer), credential, on: attributes)
        } catch {
            if !isNow { throw .errno(error) }
            _ = try refusing { () throws(Errno) in try authorize(.access(.write), credential, on: attributes) }
        }
        made.accessed = accessed
        made.modified = modified
        // Stock's: a file is not younger than its data.
        if let modified {
            let born = try locked.status(&context).born
            if (modified.seconds, modified.nanoseconds) < (born.seconds, born.nanoseconds) { made.born = modified }
        }
    }
    return made
}

/// `chmod`, `chown`, `chflags` and `utimensat`, once the file is found. `EROFS`, `EPERM`, and
/// what the filesystem says.
public func changeStatus(
    _ vnode: borrowing Use<Vnode>, _ request: StatusRequest, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) {
    if case .owner(nil, nil) = request { return }
    // Stock's: a device's flags are root's alone.
    if case .flags = request, vnode.object.kind == .characterDevice,
       !caller.credential.object.mayUse(.PRIV_VFS_CHFLAGS_DEV) {
        throw .errno(.EPERM)
    }
    try retrying(&context) { (context) throws(Refusal) in
        do throws(Refusal) {
            try vnode.object.mount.object.withWrites(&context) { (context) throws(Refusal) in
                try vnode.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                    guard let made = try change(request, of: locked, caller.credential.object, &context) else { return }
                    let attributes = try locked.attributes()
                    // `change` has decided who may: the token says for whom the change is made.
                    let token = try refusing { () throws(Errno) in
                        try authorize(.access(.none), caller.credential.object, on: attributes)
                    }
                    try locked.setStatus(made, token, &context)
                }
            }
        } catch {
            vnode.object.mount.object.prepareRetry(error, &context)
            throw error
        }
    }
}

/// Nothing may be written to an immutable file, whoever asks, which stock's filesystems
/// say before they look at the permissions. `EPERM`.
func refuseImmutable(_ flags: UInt32, _ wanted: AccessMode) throws(Refusal) {
    // `UF_IMMUTABLE` and `SF_IMMUTABLE`.
    if wanted.contains(.write) && flags & 0x0002_0002 != 0 { throw .errno(.EPERM) }
}

/// Stock's `vn_access`: `access` and `eaccess`, with the credential that the caller chose.
/// `EROFS`, `EACCES`, `EPERM`.
public func checkVnodeAccess(
    _ vnode: borrowing Use<Vnode>, _ wanted: AccessMode, _ credential: borrowing Credential, _ context: inout Sleepable
) throws(Failure) {
    if wanted == .none { return }
    let kind = vnode.object.kind
    if wanted.contains(.write) && kind != .characterDevice && kind != .fifo && kind != .socket
        && vnode.object.mount.object.isReadOnly(&context) {
        throw .errno(.EROFS)
    }
    try retrying(&context) { (context) throws(Refusal) in
        try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
            try refuseImmutable(try locked.status(&context).flags, wanted)
            let attributes = try locked.attributes()
            _ = try refusing { () throws(Errno) in try authorize(.access(wanted), credential, on: attributes) }
        }
    }
}

/// What `fstat` tells of a file that was found.
public func statusOf(_ vnode: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Failure) -> FileStatus {
    try retrying(&context) { (context) throws(Refusal) -> FileStatus in
        try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in try locked.status(&context) }
    }
}

/// `readlink`: as much of the link's text as `into` takes, without a zero. `EINVAL` for what
/// is no link.
public func readLinkText(
    _ vnode: borrowing Use<Vnode>, _ into: inout MutableRawSpan, _ context: inout Sleepable
) throws(Failure) -> Int {
    if vnode.object.kind != .link { throw .errno(.EINVAL) }
    var times = 0
    while true {
        do throws(Refusal) {
            return try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
                try locked.readLink(&into, &context)
            }
        } catch {
            if case .errno(let errno) = error { throw .errno(errno) }
            vnode.object.mount.object.prepareRetry(error, &context)
        }
        try lookAtSignals(&context)
        times += 1
        if times == 100 { log("vfs: a link is not read after 100 tries") }
    }
}

/// `fsync`, and `fdatasync` with `dataOnly`.
public func synchroniseFile(
    _ vnode: borrowing Use<Vnode>, dataOnly: Bool, _ context: inout Sleepable
) throws(Failure) {
    try retrying(&context) { (context) throws(Refusal) in
        do throws(Refusal) {
            try vnode.object.mount.object.withWriteSection(&context) { (context) throws(Refusal) in
                try vnode.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                    try locked.synchronise(dataOnly: dataOnly, &context)
                }
            }
        } catch {
            vnode.object.mount.object.prepareRetry(error, &context)
            throw error
        }
    }
}

/// `truncate`: by a path, so permission is asked now. `EISDIR` before `EACCES`, as on stock.
public func truncateByName(
    _ vnode: borrowing Use<Vnode>, to size: UInt64, sizeLimit: UInt64, _ credential: borrowing Credential,
    _ context: inout Sleepable
) throws(Failure) {
    if vnode.object.kind == .directory { throw .errno(.EISDIR) }
    try checkVnodeAccess(vnode, .write, credential, &context)
    // A device's truncation does nothing, and a fifo's too.
    if vnode.object.kind != .file { return }
    if size > sizeLimit { throw .overFileLimit }
    try truncateVnode(vnode, to: size, &context)
}

/// What a filesystem says to `pathconf`. `EINVAL` for what it has no answer to.
public func pathLimit(
    _ vnode: borrowing Use<Vnode>, _ limit: PathLimit, _ context: inout Sleepable
) throws(Failure) -> Int64 {
    try retrying(&context) { (context) throws(Refusal) -> Int64 in
        try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in try locked.limit(limit) }
    }
}
