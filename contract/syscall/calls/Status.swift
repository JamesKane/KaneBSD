// SPDX-License-Identifier: BSD-2-Clause
import ABI
import CFreeBSD
import Core
import KernelFoundation
import Processes
import Security
import Vfs

// `struct stat`, the changes of a file's status, and the calls about filesystems.

// MARK: struct stat

private func kindBits(_ kind: VnodeKind) -> UInt16 {
    switch kind {
    case .fifo: 0o010000
    case .characterDevice: 0o020000
    case .directory: 0o040000
    case .file: 0o100000
    case .link: 0o120000
    case .socket: 0o140000
    }
}

private func time(_ time: Timestamp) -> timespec {
    var made = timespec()
    made.tv_sec = Int(time.seconds)
    made.tv_nsec = Int(time.nanoseconds)
    return made
}

/// Stock's `struct stat` at `to`. A pipe is on no filesystem, and has no device.
@inline(never) func writeStatus(
    _ status: FileStatus, isMountRoot: Bool, to: UserOutput, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    var words = InlineArray<28, UInt64>(repeating: 0)
    let isDevice = status.kind == .characterDevice
    let isPipe = status.kind == .fifo && status.volume == 0
    let target = to.rawValue
    try withRecord(CFreeBSD.stat.self, in: &words, fill: { made in
        made.st_dev = dev_t(status.volume)
        made.st_ino = ino_t(status.id)
        made.st_nlink = nlink_t(status.links)
        made.st_mode = mode_t(kindBits(status.kind) | status.mode)
        made.st_bsdflags = isMountRoot ? 2 : 0
        made.st_uid = status.owner
        made.st_gid = status.group
        // Stock's `NODEV` for a file that stands for no device.
        made.st_rdev = isDevice ? dev_t(status.device) : isPipe ? 0 : dev_t.max
        made.st_atim = time(status.accessed)
        made.st_mtim = time(status.modified)
        made.st_ctim = time(status.changed)
        made.st_birthtim = time(status.born)
        made.st_size = off_t(status.size)
        made.st_blocks = blkcnt_t(status.blocks)
        // Stock's `vop_stdstat` gives no file less than a page.
        made.st_blksize = blksize_t(max(status.blockSize, 4096))
        made.st_flags = fflags_t(status.flags)
        made.st_gen = __uint64_t(status.generation)
    }, lend: { (bytes) throws(Errno) in try send(bytes, to: target, caller, &context) })
}

/// `fstat` of a descriptor, of any kind.
@inline(never) func writeStatusOfDescriptor(
    _ descriptor: Descriptor, to: UserOutput, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) {
    let file = try or { () throws(Errno) in try caller.file.files.object.file(descriptor, .CAP_FSTAT, &context) }
    var made: FileStatus? = nil
    var failure: Failure? = nil
    do throws(Failure) {
        made = try file.status(&context)
    } catch {
        failure = error
    }
    var vnode: Use<Vnode>? = file.vnodeUse()
    var isRoot = false
    switch vnode {
    case .some(let vnode): isRoot = isMountRoot(vnode)
    case .none: break
    }
    vnode.take()?.end(&context)
    file.end(&context)
    if let failure { throw failure }
    if let made {
        try or { () throws(Errno) in try writeStatus(made, isMountRoot: isRoot, to: to, caller, &context) }
    }
}

extension Fstat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try writeStatusOfDescriptor(file, to: status, caller, &context)
        return .value(0)
    }
}

// MARK: Changes

/// Walks to the file of a change, or takes its descriptor's, and changes it. A descriptor
/// that is on no vnode is `EINVAL`.
@inline(never) private func apply(
    _ request: StatusRequest, to name: FileName, _ needed: CapabilityRights, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) -> Reply {
    switch name {
    case .descriptor(let descriptor):
        try withVnode(of: descriptor, needed, caller, &context) { (vnode, context) throws(Failure) in
            try changeStatus(vnode, request, caller.file, &context)
        }
    case .path(let at, let options):
        try withFile(at, needed, options, caller, &context) { (vnode, context) throws(Failure) in
            try changeStatus(vnode, request, caller.file, &context)
        }
    }
    return .value(0)
}

extension Chmod: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.mode(change.mode), to: change.file, .CAP_FCHMOD, caller, &context)
    }
}
extension Lchmod: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.mode(change.mode), to: change.file, .CAP_FCHMOD, caller, &context)
    }
}
extension Fchmod: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.mode(change.mode), to: change.file, .CAP_FCHMOD, caller, &context)
    }
}
extension Fchmodat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.mode(change.mode), to: change.file, .CAP_FCHMOD, caller, &context)
    }
}
extension Chown: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.owner(change.owner, group: change.group), to: change.file, .CAP_FCHOWN, caller, &context)
    }
}
extension Lchown: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.owner(change.owner, group: change.group), to: change.file, .CAP_FCHOWN, caller, &context)
    }
}
extension Fchown: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.owner(change.owner, group: change.group), to: change.file, .CAP_FCHOWN, caller, &context)
    }
}
extension Fchownat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.owner(change.owner, group: change.group), to: change.file, .CAP_FCHOWN, caller, &context)
    }
}
extension Chflags: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.flags(change.flags), to: change.file, .CAP_FCHFLAGS, caller, &context)
    }
}
extension Lchflags: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.flags(change.flags), to: change.file, .CAP_FCHFLAGS, caller, &context)
    }
}
extension Fchflags: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.flags(change.flags), to: change.file, .CAP_FCHFLAGS, caller, &context)
    }
}
extension Chflagsat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try apply(.flags(change.flags), to: change.file, .CAP_FCHFLAGS, caller, &context)
    }
}

// MARK: Times

/// The two times of `utimes` and its sisters, two `struct timeval`, which are read before
/// the file is looked for. `EFAULT`, `EINVAL`.
private func timeValues(
    _ from: UserInput, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) -> StatusRequest {
    if from.rawValue == 0 {
        let now = fileTimeNow()
        return .times(accessed: now, modified: now, isNow: true)
    }
    let values = try caller.space.object.read((Int, Int, Int, Int).self, from, &context)
    if values.1 < 0 || values.1 >= 1_000_000 || values.3 < 0 || values.3 >= 1_000_000 { throw .EINVAL }
    return .times(
        accessed: Timestamp(seconds: Int64(values.0), nanoseconds: UInt32(values.1 * 1000)),
        modified: Timestamp(seconds: Int64(values.2), nanoseconds: UInt32(values.3 * 1000)), isNow: false)
}

/// One `struct timespec` of `utimensat`: nil for `UTIME_OMIT`.
private func timeOf(_ seconds: Int, _ nanoseconds: Int, now: Timestamp) throws(Errno) -> Timestamp? {
    if nanoseconds == -2 { return nil }
    if nanoseconds == -1 { return now }
    if nanoseconds < 0 || nanoseconds >= 1_000_000_000 { throw .EINVAL }
    return Timestamp(seconds: Int64(seconds), nanoseconds: UInt32(nanoseconds))
}

/// The times of `utimensat` and `futimens`. Nil: both are to be left.
private func timeSpecs(
    _ from: UserInput, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) -> StatusRequest? {
    let now = fileTimeNow()
    if from.rawValue == 0 { return .times(accessed: now, modified: now, isNow: true) }
    let values = try caller.space.object.read((Int, Int, Int, Int).self, from, &context)
    let accessed = try timeOf(values.0, values.1, now: now)
    let modified = try timeOf(values.2, values.3, now: now)
    if values.1 == -2 && values.3 == -2 { return nil }
    return .times(accessed: accessed, modified: modified, isNow: values.1 == -1 && values.3 == -1)
}

@inline(never) private func setTimes(
    _ change: TimesChange, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    let request = try or { () throws(Errno) in try timeValues(change.times, caller, &context) }
    return try apply(request, to: change.file, .CAP_FUTIMES, caller, &context)
}

extension Utimes: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try setTimes(change, caller, &context)
    }
}
extension Lutimes: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try setTimes(change, caller, &context)
    }
}
extension Futimes: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try setTimes(change, caller, &context)
    }
}
extension Futimesat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try setTimes(change, caller, &context)
    }
}

extension Utimensat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let request = try or { () throws(Errno) in try timeSpecs(change.times, caller, &context) }
        // With both left out the file is still looked for.
        guard let request else {
            if case .path(let at, let options) = change.file {
                try withFile(at, .CAP_FUTIMES, options, caller, &context) { (_, _) throws(Failure) in }
            }
            return .value(0)
        }
        return try apply(request, to: change.file, .CAP_FUTIMES, caller, &context)
    }
}

extension Futimens: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        // With both left out the descriptor is not looked at.
        guard let request = try or({ () throws(Errno) in try timeSpecs(change.times, caller, &context) }) else {
            return .value(0)
        }
        return try apply(request, to: change.file, .CAP_FUTIMES, caller, &context)
    }
}

extension Truncate: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let size = UInt64(size)
        try withFile(at, .CAP_LOOKUP, .none, caller, &context) { (vnode, context) throws(Failure) in
            try truncateByName(vnode, to: size, sizeLimit: caller.file.limits.object[.fileSize].current,
                               caller.file.credential.object, &context)
        }
        return .value(0)
    }
}

// MARK: pathconf

/// Stock's `_PC_` numbers that a filesystem answers.
private func limit(named name: Int32) -> PathLimit? {
    switch name {
    case 1: .links
    case 2: .lineLength
    case 3: .inputLength
    case 4: .nameLength
    case 6: .pipeBuffer
    case 7: .chownRestricted
    case 8: .noTruncation
    case 9: .disabledCharacter
    case 12: .fileSizeBits
    case 18: .symbolicLinkLength
    case 21: .minimumHole
    case 55: .synchronisedWrites
    case 68: .hiddenAndSystemFlags
    case 63: .macLabels
    case 71: .noCache
    default: nil
    }
}

/// What every filesystem answers alike (stock's `vop_stdpathconf`), and the rest from the
/// filesystem.
private func pathValue(
    _ vnode: borrowing Use<Vnode>, _ name: Int32, _ context: inout Sleepable
) throws(Failure) -> Int64 {
    switch name {
    // `_PC_ASYNC_IO` is `_POSIX_ASYNCHRONOUS_IO`, `_PC_PATH_MAX` is `PATH_MAX`.
    case 53: return 200112
    case 5: return 1024
    // ACLs, labels, attributes and the like, of which there is nothing.
    case 59, 61, 62, 64, 65, 66, 67, 69, 70: return 0
    default:
        guard let limit = limit(named: name) else { throw .errno(.EINVAL) }
        return try pathLimit(vnode, limit, &context)
    }
}

@inline(never) private func pathconf(
    _ file: FileName, _ name: Int32, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Reply {
    var value: Int64 = 0
    if case .path(let at, let options) = file {
        try withFile(at, .CAP_LOOKUP, options, caller, &context) { (vnode, context) throws(Failure) in
            value = try pathValue(vnode, name, &context)
        }
    }
    return .value(UInt(truncatingIfNeeded: value))
}

extension Pathconf: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try pathconf(file, name, caller, &context)
    }
}
extension Lpathconf: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try pathconf(file, name, caller, &context)
    }
}

extension Fpathconf: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let opened = try or { () throws(Errno) in try caller.file.files.object.file(file, .CAP_FPATHCONF, &context) }
        var vnode: Use<Vnode>? = opened.vnodeUse()
        var value: Int64 = 200112
        var failure: Failure? = nil
        do throws(Failure) {
            if name != 53 {
                switch vnode {
                case .some(let vnode): value = try pathValue(vnode, name, &context)
                case .none:
                    if opened.object.kind != .pipe { throw .errno(.EOPNOTSUPP) }
                    // `PIPE_BUF`.
                    if name != 6 { throw .errno(.EINVAL) }
                    value = 512
                }
            }
        } catch {
            failure = error
        }
        vnode.take()?.end(&context)
        opened.end(&context)
        if let failure { throw failure }
        return .value(UInt(truncatingIfNeeded: value))
    }
}

// MARK: statfs

/// The bytes of stock's `struct statfs`, and where its parts are. It is large, so it is
/// written in pieces: the numbers, the name of the type, and the two paths.
private var statfsBytes: UInt { 2344 }
private var statfsHeadBytes: Int { 296 }
private var mountNameBytes: Int { 1024 }

/// `count` zeros at `at`.
private func clear(_ at: UInt, _ count: Int, _ caller: borrowing Caller, _ context: inout Sleepable) throws(Errno) {
    let zeros = InlineArray<64, UInt8>(repeating: 0)
    var done = 0
    while done < count {
        let part = min(count - done, 64)
        try send(zeros.span.bytes.extracting(0..<part), to: at &+ UInt(done), caller, &context)
        done += part
    }
}

@inline(never) private func writeHead(
    _ statistics: MountStatistics, isPrivileged: Bool, to: UInt, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) {
    var head = InlineArray<37, UInt64>(repeating: 0)
    // `STATFS_VERSION`. `f_type` is the number that stock gives a filesystem as it loads:
    // nothing fixes it.
    head[0] = 0x2014_0518
    // `MNT_LOCAL`, `MNT_RDONLY`, `MNT_ROOTFS`.
    head[1] = (statistics.isLocal ? 0x1000 : 0) | (statistics.isReadOnly ? 1 : 0) | (statistics.isRoot ? 0x4000 : 0)
    let volume = statistics.volume
    head[2] = volume.blockSize
    head[3] = volume.transferSize
    head[4] = volume.blocks
    head[5] = volume.free
    head[6] = UInt64(bitPattern: volume.available)
    head[7] = volume.nodes
    head[8] = UInt64(bitPattern: volume.freeNodes)
    // `f_namemax`, and `f_owner`, root.
    head[23] = UInt64(Name255.length)
    // Only the privileged learn `f_fsid`.
    head[24] = isPrivileged ? statistics.number : 0
    // `f_fstypename`, at 280.
    let type = statistics.type
    var names = InlineArray<2, UInt64>(repeating: 0)
    for index in 0..<min(type.utf8CodeUnitCount, 15) {
        names[index / 8] |= UInt64(type.bytes.load(fromByteOffset: index, as: UInt8.self)) << (8 * (index % 8))
    }
    head[35] = names[0]
    head[36] = names[1]
    try send(head.span.bytes, to: to, caller, &context)
}

private enum Name255 { static var length: Int { 255 } }

/// One `struct statfs` at `to`.
@inline(never) private func writeStatistics(
    of mount: borrowing Ref<Mount>, to: UInt, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) {
    let statistics = try statisticsOf(mount, &context)
    let isPrivileged = caller.file.credential.object.mayUse(.PRIV_VFS_GENERATION)
    try or { () throws(Errno) in
        _ = try UserRange(to, count: Int(statfsBytes))
        try writeHead(statistics, isPrivileged: isPrivileged, to: to, caller, &context)
    }
    // `f_mntfromname`: what these filesystems are mounted from is their type's name.
    let type = statistics.type
    let from = to &+ UInt(statfsHeadBytes), on = from &+ UInt(mountNameBytes)
    try or { () throws(Errno) in
        try send(type.bytes, to: from, caller, &context)
        try clear(from &+ UInt(type.utf8CodeUnitCount), mountNameBytes - type.utf8CodeUnitCount, caller, &context)
    }
    let path = try mountPath(mount, &context)
    try path.withBytes { (bytes) throws(Failure) in
        try or { () throws(Errno) in
            try send(bytes, to: on, caller, &context)
            try clear(on &+ UInt(bytes.byteCount), mountNameBytes - bytes.byteCount, caller, &context)
        }
    }
}

extension Statfs: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let to = buffer.rawValue
        try withFile(at, .CAP_LOOKUP, .none, caller, &context) { (vnode, context) throws(Failure) in
            try writeStatistics(of: vnode.object.mount, to: to, caller, &context)
        }
        return .value(0)
    }
}

extension Fstatfs: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let to = buffer.rawValue
        try withVnode(of: file, .CAP_FSTATFS, caller, &context) { (vnode, context) throws(Failure) in
            try writeStatistics(of: vnode.object.mount, to: to, caller, &context)
        }
        return .value(0)
    }
}

extension Getfsstat: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let all = mountCount(&context)
        if buffer.rawValue == 0 || size == 0 { return .value(UInt(all)) }
        let wanted = min(all, size / Int(statfsBytes))
        var done = 0
        while done < wanted {
            guard let found = mount(at: done, &context) else { break }
            try writeStatistics(of: found, to: buffer.rawValue &+ UInt(done) &* statfsBytes, caller, &context)
            done += 1
        }
        return .value(UInt(done))
    }
}
