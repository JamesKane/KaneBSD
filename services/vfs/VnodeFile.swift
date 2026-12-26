// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// An open file on a vnode (docs/lld/vnode-layer.md, Open files): `open`, and what its `read`,
// `write` and truncation do with one part. `ReadWrite` holds the offset and the range, and
// the program's pages, around them.

/// The body of a file on a vnode: the use that keeps the vnode, and its place among those who
/// write it.
struct VnodeFile: FileBody, ~Copyable {
    static var kind: FileKind { .vnode }

    let vnode: Use<Vnode>
    let isWriter: Bool
    /// What stock's `tmpfs_write` asks of the credential that opened the file.
    let keepsSetIds: Bool

    // Without it the compiler (6.4.4) fails over the type's metadata, which it then makes
    // with the generic `deinit` of the field.
    deinit {}

    /// A directory's offset is where its reading has come to.
    var hasOffset: Bool { vnode.object.kind == .file || vnode.object.kind == .directory }

    borrowing func vnodeUse() -> Use<Vnode>? { vnode.share() }

    borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        if vnode.object.kind == .directory { throw .errno(.EISDIR) }
        while true {
            do throws(Refusal) {
                try readOnce(&data, transfer, &context)
                return
            } catch {
                if case .errno(let errno) = error { throw .errno(errno) }
                vnode.object.mount.object.prepareRetry(error, &context)
                try lookAtSignals(&context)
            }
        }
    }

    /// Appends to what was read before, so a second try goes on where the first one stopped.
    @inline(never) private borrowing func readOnce(
        _ data: inout DataMover, _ transfer: Transfer, _ context: inout Sleepable
    ) throws(Refusal) {
        try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
            let (at, overflow) = transfer.offset.addingReportingOverflow(UInt64(data.moved))
            if overflow { return }
            try locked.read(at: at, &data, &context)
            // The program's memory ended before the file does.
            if transfer.isCut && data.remaining == 0 {
                if try locked.status(&context).size > transfer.offset + UInt64(data.moved) { throw .errno(.EFAULT) }
            }
        }
    }

    borrowing func write(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        // Nothing can be held: a filesystem is not asked to write nothing.
        if data.remaining == 0 && transfer.isCut { throw .errno(.EFAULT) }
        var times = 0
        // Where this part began, once that is known.
        var start: UInt64? = nil
        while true {
            do throws(Refusal) {
                if try writeOnce(&data, &transfer, &start, &context) { break }
            } catch {
                if case .errno(let errno) = error {
                    // The process's limit, and not the filesystem's, is told apart. A process
                    // without one has no offset past it: the largest is the filesystem's.
                    if errno == .EFBIG && vnode.object.kind == .file, let start,
                       transfer.sizeLimit < UInt64(Int64.max),
                       start >= transfer.sizeLimit || UInt64(data.moved) >= transfer.sizeLimit - start {
                        throw .overFileLimit
                    }
                    throw .errno(errno)
                }
                // Outside the write section by now, and with nothing locked.
                vnode.object.mount.object.prepareRetry(error, &context)
            }
            try lookAtSignals(&context)
            times += 1
            if times == 100 { log("vfs: a write is not done after 100 tries") }
        }
    }

    /// One hold of the vnode's lock. False: the filesystem took a part, and is asked again.
    @inline(never) private borrowing func writeOnce(
        _ data: inout DataMover, _ transfer: inout Transfer, _ start: inout UInt64?, _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        try vnode.object.mount.object.withWrites(&context) { (context) throws(Refusal) -> Bool in
            try vnode.object.withExclusive(&context) { (locked, context) throws(Refusal) -> Bool in
                try write(&locked, &data, &transfer, &start, &context)
            }
        }
    }

    private borrowing func write(
        _ locked: inout LockedVnode, _ data: inout DataMover, _ transfer: inout Transfer, _ start: inout UInt64?,
        _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        let isRegular = vnode.object.kind == .file
        if start == nil {
            // The range of an append is the whole file, so nobody else moves the end meanwhile.
            if transfer.mode.contains(.append) && isRegular {
                transfer.offset = try locked.status(&context).size
            }
            start = transfer.offset
        }
        let (at, overflow) = start!.addingReportingOverflow(UInt64(data.moved))
        // No file is longer than an offset can say, and a regular one not past the limit.
        let limit = isRegular ? min(transfer.sizeLimit, UInt64(Int64.max)) : UInt64(Int64.max)
        if overflow || at >= limit { throw .errno(.EFBIG) }
        let left = data.remaining
        try data.withLimit(Int(min(limit - at, UInt64(Int.max)))) { (data) throws(Refusal) in
            try locked.write(at: at, &data, &context)
        }
        if !keepsSetIds && isRegular && left != data.remaining { try locked.clearSetIds(&context) }
        if transfer.mode.contains(.synchronise) || transfer.mode.contains(.synchroniseData) {
            try locked.synchronise(dataOnly: !transfer.mode.contains(.synchronise), &context)
        }
        // Done, or cut off by the limit: what is left is then for no further try.
        if data.remaining == 0 {
            if transfer.isCut { throw .errno(.EFAULT) }
            return true
        }
        return left != data.remaining && at + UInt64(left - data.remaining) >= limit
    }

    borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus {
        try retrying(&context) { (context) throws(Refusal) -> FileStatus in
            try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in try locked.status(&context) }
        }
    }

    borrowing func truncate(to size: UInt64, _ transfer: Transfer, _ context: inout Sleepable) throws(Failure) {
        if vnode.object.kind == .file && size > transfer.sizeLimit { throw .overFileLimit }
        try truncateVnode(vnode, to: size, &context)
    }

    consuming func close(_ context: inout Sleepable) {
        if isWriter { vnode.object.removeWriter(&context) }
        // A type with a `deinit` is not taken apart: a second use outlives the body's, and is
        // the one that ends with the caller's context.
        let last = vnode.share()
        _ = consume self
        last.end(&context)
    }
}

/// With the whole file as its range, so that it is never inside somebody's `write`.
@inline(never) func truncateVnode(
    _ vnode: borrowing Use<Vnode>, to size: UInt64, _ context: inout Sleepable
) throws(Failure) {
    if vnode.object.kind == .directory { throw .errno(.EISDIR) }
    let place = lockFileRange(vnode, .whole, isAlone: true, &context)
    defer { unlockFileRange(vnode, place, &context) }
    var times = 0
    while true {
        do throws(Refusal) {
            try vnode.object.mount.object.withWrites(&context) { (context) throws(Refusal) in
                try vnode.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                    try locked.truncate(to: size, &context)
                }
            }
            return
        } catch {
            if case .errno(let errno) = error { throw .errno(errno) }
            vnode.object.mount.object.prepareRetry(error, &context)
        }
        try lookAtSignals(&context)
        times += 1
        if times == 100 { log("vfs: a truncation is not done after 100 tries") }
    }
}

/// The range of a vnode's file, which the thread's list of locks knows.
func lockFileRange(
    _ vnode: borrowing Use<Vnode>, _ range: FileRange, isAlone: Bool, _ context: inout Sleepable
) -> Int {
    willTake(.range, UInt64(vnode.objectAddress))
    return lockRange(vnode.object.ranges, KernelWorld(), range, isAlone: isAlone, &context)
}

func unlockFileRange(_ vnode: borrowing Use<Vnode>, _ place: Int, _ context: inout Sleepable) {
    unlockRange(vnode.object.ranges, KernelWorld(), place, &context)
    hasReleased(UInt64(vnode.objectAddress))
}

/// The checks that `open` makes of a file that was there, in stock's order
/// (`vn_open_vnode`).
@inline(never) private func mayOpen(
    _ vnode: borrowing Use<Vnode>, _ mode: OpenMode, _ options: OpenOptions, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) {
    let kind = vnode.object.kind
    if kind == .link { throw .errno(.EMLINK) }
    if options.contains(.directory) && kind != .directory { throw .errno(.ENOTDIR) }
    if kind == .socket { throw .errno(.EOPNOTSUPP) }
    var wanted = AccessMode.none
    if mode.contains(.write) || options.contains(.truncate) {
        if kind == .directory { throw .errno(.EISDIR) }
        wanted = wanted | .write
        if vnode.object.mount.object.isReadOnly(&context) && kind == .file { throw .errno(.EROFS) }
    }
    if mode.contains(.read) { wanted = wanted | .read }
    if mode.contains(.append) && mode.contains(.write) { wanted = wanted | .append }
    if mode.contains(.run) { wanted = wanted | .execute }
    if wanted == .none { return }
    let asked = wanted
    try retrying(&context) { (context) throws(Refusal) in
        try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
            try refuseImmutable(try locked.status(&context).flags, asked)
            let attributes = try locked.attributes()
            _ = try refusing { () throws(Errno) in
                try authorize(.access(asked), caller.credential.object, on: attributes)
            }
        }
    }
}

/// What `open` gives: a file, or, for `/dev/fd/3`, the descriptor whose file it is to be
/// again. The caller copies that one (`DescriptorTable.duplicate`), with its rights.
public enum OpenResult: ~Copyable {
    case file(Use<File>)
    case descriptor(Descriptor)
}

/// How a device's node is opened: a function of the device's module, and the number by which
/// it knows the device. It is called with nothing locked, and the use of the vnode is its.
public struct DeviceOpener: BitwiseCopyable {
    public typealias Code = @convention(thin) (
        UInt64, consuming Use<Vnode>, OpenMode, borrowing FileCaller, inout Sleepable
    ) throws(Failure) -> OpenResult
    let code: Code
    let number: UInt64
    /// Stock's `VV_ISTTY`: `pathconf` answers more for it, and `revoke` hangs it up.
    let marksTerminal: Bool
    public init(number: UInt64, isTerminal: Bool = false, _ code: Code) {
        self.number = number
        self.code = code
        marksTerminal = isTerminal
    }
    public var isTerminal: Bool { marksTerminal }
    public var terminalNumber: UInt64? { marksTerminal ? number : nil }
}

/// An open file on a vnode, which was there unless `isNew`: then permission is not asked, as
/// on stock. The use of the vnode is the file's from here on, and ends with it on an error.
public func openVnode(
    _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ options: OpenOptions, isNew: Bool,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Use<File> {
    try onlyFile(openVnodeFully(vnode, mode, options, isNew: isNew, caller, &context))
}

/// `/dev/fd/N` is no file of its own: only `openPath` opens it, whose caller copies the
/// descriptor. A file taken from it here would lose the descriptor's rights.
private func onlyFile(_ opened: consuming OpenResult) throws(Failure) -> Use<File> {
    switch consume opened {
    case .file(let file): return file
    case .descriptor: throw .errno(.ENXIO)
    }
}

private func openVnodeFully(
    _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ options: OpenOptions, isNew: Bool,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    do throws(Failure) {
        if !isNew { try mayOpen(vnode, mode, options, caller, &context) }
        // Pipes by name come with their own job.
        if vnode.object.kind == .fifo { throw .errno(.EOPNOTSUPP) }
    } catch {
        vnode.end(&context)
        throw error
    }
    if vnode.object.kind == .characterDevice { return try openDevice(vnode, mode, caller, &context) }
    let keepsSetIds = caller.credential.object.mayUse(.PRIV_VFS_RETAINSUGID)
    return .file(try openRegular(vnode, mode, options, isNew: isNew, keepsSetIds: keepsSetIds, &context))
}

/// `O_TRUNC` does nothing to a device.
@inline(never) private func openDevice(
    _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    let opener: DeviceOpener?
    do throws(Failure) {
        opener = try retrying(&context) { (context) throws(Refusal) -> DeviceOpener? in
            try vnode.object.withShared(&context) { (locked, _) throws(Refusal) in try locked.device() }
        }
    } catch {
        vnode.end(&context)
        throw error
    }
    guard let opener else {
        vnode.end(&context)
        throw .errno(.ENXIO)
    }
    return try opener.code(opener.number, vnode, mode, caller, &context)
}

private func openRegular(
    _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ options: OpenOptions, isNew: Bool, keepsSetIds: Bool,
    _ context: inout Sleepable
) throws(Failure) -> Use<File> {
    let isWriter = mode.contains(.write)
    if isWriter {
        do throws(Errno) {
            try vnode.object.addWriter(&context)
        } catch {
            vnode.end(&context)
            throw .errno(error)
        }
    }
    // For the count and the truncation, which outlive the body.
    let kept = vnode.share()
    do throws(Failure) {
        let file: Use<File>
        do throws(Errno) {
            file = try File.open(VnodeFile(vnode: vnode, isWriter: isWriter, keepsSetIds: keepsSetIds), mode)
        } catch {
            if isWriter { kept.object.removeWriter(&context) }
            throw .errno(error)
        }
        if options.contains(.truncate) && !isNew && kept.object.kind == .file {
            do throws(Failure) {
                try truncateOnOpen(kept, isWriter: isWriter, &context)
            } catch {
                file.end(&context)
                throw error
            }
        }
        kept.end(&context)
        return file
    } catch {
        kept.end(&context)
        throw error
    }
}

/// `O_TRUNC`, also of a file that is opened only to be read.
private func truncateOnOpen(_ vnode: borrowing Use<Vnode>, isWriter: Bool, _ context: inout Sleepable) throws(Failure) {
    if !isWriter {
        do throws(Errno) { try vnode.object.addWriter(&context) } catch { throw .errno(error) }
    }
    defer {
        if !isWriter { vnode.object.removeWriter(&context) }
    }
    try truncateVnode(vnode, to: 0, &context)
}

/// `openat`, up to the descriptor, which the caller enters when this has succeeded: so nobody
/// sees one half made, and with a full table the file is made all the same, as on stock.
/// `mode` says what for, `creationMode` the permissions of a new file.
public func openPath(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ mode: OpenMode, _ options: OpenOptions = .none,
    creationMode: UInt16 = 0, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    // Stock's: with `O_DIRECTORY` nothing is made. `O_CREAT` alone is passed over, and with
    // `O_EXCL` it is refused.
    let isLook = options.contains(.directory)
    if options.contains(.create) && isLook && options.contains(.exclusive) { throw .errno(.EINVAL) }
    if options.contains(.create) && !isLook {
        var how = CreateOptions.none
        if options.contains(.exclusive) { how = how | .exclusive }
        if options.contains(.noFollow) { how = how | .noFollow }
        if options.contains(.beneath) { how = how | .beneath }
        let opened = try openOrCreate(from: descriptor, path, mode: creationMode, how, caller, &context)
        let isNew = opened.isNew
        return try openVnodeFully(opened.take(), mode, options, isNew: isNew, caller, &context)
    }
    var how = WalkOptions.none
    if options.contains(.noFollow) { how = how | .noFollow }
    if options.contains(.beneath) { how = how | .beneath }
    if options.contains(.directory) { how = how | .directory }
    if options.contains(.emptyPath) { how = how | .emptyPath }
    let vnode = try walk(from: descriptor, path, how, caller, &context)
    return try openVnodeFully(vnode, mode, options, isNew: false, caller, &context)
}

/// `openPath`, for a caller that wants a file: `ENXIO` for `/dev/fd/N`.
public func openFile(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ mode: OpenMode, _ options: OpenOptions = .none,
    creationMode: UInt16 = 0, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Use<File> {
    try onlyFile(openPath(from: descriptor, path, mode, options, creationMode: creationMode, caller, &context))
}

extension Vnode {
    /// How many ranges of the file are held or waited for, for tests.
    public borrowing func rangesInUse(_ context: inout Sleepable) -> Int {
        ranges.withLock(&context) { list, _ in list.inUse }
    }
}
