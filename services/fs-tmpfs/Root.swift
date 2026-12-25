// SPDX-License-Identifier: BSD-2-Clause
import Archive
import Core
import KernelFoundation
import Security
import Vfs

// The root filesystem at boot (docs/lld/vnode-layer.md, Mounts): a `tmpfs`, and into it the
// archive that the loader preloaded, made with the calls that a program would make.

/// Why there is no root, or only a part of it.
public enum RootError: Error, Equatable {
    /// `vfs.root.mountfrom` names no filesystem that we can mount.
    case noFilesystem
    /// An option of `vfs.root.mountfrom.options`, or the mount itself.
    case mount(Errno)
    case archive(ArchiveError)
    /// The entry with this number, from 0, could not be made.
    case entry(Int, Errno)
}

private func isText(_ bytes: RawSpan, _ range: Range<Int>, _ expected: StaticString) -> Bool {
    let text = expected.bytes
    if range.count != text.byteCount { return false }
    for index in 0..<text.byteCount
    where bytes.load(fromByteOffset: range.lowerBound + index, as: UInt8.self)
        != text.load(fromByteOffset: index, as: UInt8.self) {
        return false
    }
    return true
}

/// The next of the pieces of `text` that `separator` divides, from `at` on. Nil at the end.
private func piece(_ text: RawSpan, _ separator: UInt8, _ at: inout Int) -> Range<Int>? {
    while at < text.byteCount && text.load(fromByteOffset: at, as: UInt8.self) == separator { at += 1 }
    if at == text.byteCount { return nil }
    let start = at
    while at < text.byteCount && text.load(fromByteOffset: at, as: UInt8.self) != separator { at += 1 }
    return start..<at
}

/// What the two settings of the loader say of the root.
public struct RootSettings: BitwiseCopyable {
    public var options = Options()
    public var isReadOnly = false

    /// `mountfrom` is stock's `vfs.root.mountfrom`: `type:what` entries with spaces between
    /// them, tried in turn, of which we have `tmpfs` alone. Empty is `tmpfs`. `options` is
    /// `vfs.root.mountfrom.options`: `name=value` entries with commas between them.
    public init(mountfrom: RawSpan, options text: RawSpan) throws(RootError) {
        var at = 0
        var isFound = false, isNamed = false
        while let entry = piece(mountfrom, 0x20, &at) {
            isNamed = true
            var colon = entry.lowerBound
            while colon < entry.upperBound && mountfrom.load(fromByteOffset: colon, as: UInt8.self) != 0x3a { colon += 1 }
            if isText(mountfrom, entry.lowerBound..<colon, "tmpfs") { isFound = true }
        }
        if isNamed && !isFound { throw .noFilesystem }
        at = 0
        while let option = piece(text, 0x2c, &at) {
            var equals = option.lowerBound
            while equals < option.upperBound && text.load(fromByteOffset: equals, as: UInt8.self) != 0x3d { equals += 1 }
            if isText(text, option, "ro") {
                isReadOnly = true
            } else if !isText(text, option, "rw") {
                let value = min(equals + 1, option.upperBound)..<option.upperBound
                do throws(Errno) {
                    try options.set(text.extracting(option.lowerBound..<equals), text.extracting(value))
                } catch {
                    throw .mount(error)
                }
            }
        }
    }
}

/// The most that a path can have (`PATH_MAX`, with its zero).
private var pathBytes: Int { 1024 }

/// Makes what the archive holds under `caller`'s current directory, which is also its root.
/// The caller has root's credential and no creation mask. A later entry of a name replaces
/// an earlier one, as stock's `tar` does.
public func unpack(_ archive: RawSpan, as caller: borrowing FileCaller, _ context: inout Sleepable) throws(RootError) {
    var reader = ArchiveReader(archive)
    var number = 0
    while let entry = try next(&reader) {
        try make(entry, number, caller, &context)
        number += 1
    }
    // What is made in a directory changes its times, so the directories' come last.
    var again = ArchiveReader(archive)
    number = 0
    while let entry = try next(&again) {
        if entry.kind == .directory { try setDirectory(entry, number, caller, &context) }
        number += 1
    }
}

@_lifetime(&reader)
private func next(_ reader: inout ArchiveReader) throws(RootError) -> ArchiveEntry? {
    do throws(ArchiveError) { return try reader.next() } catch { throw .archive(error) }
}

/// The entry's path, or that of what it links to, in `buffer`. Returns its length.
private func path(
    _ entry: borrowing ArchiveEntry, _ buffer: inout InlineArray<1024, UInt8>, ofTarget: Bool = false
) throws(RootError) -> Int {
    var span = buffer.mutableSpan
    var bytes = span.mutableBytes
    do throws(ArchiveError) {
        return ofTarget ? try entry.linkPath(into: &bytes) : try entry.path(into: &bytes)
    } catch {
        throw .archive(error)
    }
}

/// One entry, with the directories above it that the archive left out.
@inline(never) private func make(
    _ entry: borrowing ArchiveEntry, _ number: Int, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(RootError) {
    var buffer = InlineArray<1024, UInt8>(repeating: 0)
    let count = try path(entry, &buffer)
    if count == 0 {
        // The top: its attributes are set with the other directories'.
        if entry.kind != .directory { throw .entry(number, .EINVAL) }
        return
    }
    let name = buffer.span.bytes.extracting(0..<count)
    // Once as it is, once after the parents are made, and once after what was there is gone.
    var tries = 0
    while true {
        do throws(Failure) {
            return try create(entry, name, caller, &context)
        } catch {
            tries += 1
            guard case .errno(let errno) = error else { throw .entry(number, .EINTR) }
            do throws(Failure) {
                if errno == .ENOENT && tries < 3 {
                    try makeParents(name, caller, &context)
                } else if errno == .EEXIST && tries < 3 {
                    if try isDirectory(name, caller, &context) {
                        if entry.kind == .directory { return }
                        throw .errno(.EISDIR)
                    }
                    try unlink(from: nil, name, .none, caller, &context)
                } else {
                    throw .errno(errno)
                }
            } catch {
                guard case .errno(let errno) = error else { throw .entry(number, .EINTR) }
                throw .entry(number, errno)
            }
        }
    }
}

private func makeParents(_ name: RawSpan, _ caller: borrowing FileCaller, _ context: inout Sleepable) throws(Failure) {
    for index in 1..<name.byteCount where name.load(fromByteOffset: index, as: UInt8.self) == 0x2f {
        do throws(Failure) {
            try createDirectory(from: nil, name.extracting(0..<index), mode: 0o755, caller, &context).end(&context)
        } catch {
            if error != .errno(.EEXIST) { throw error }
        }
    }
}

private func isDirectory(_ name: RawSpan, _ caller: borrowing FileCaller, _ context: inout Sleepable)
    throws(Failure) -> Bool {
    let found = try walk(from: nil, name, .noFollow, caller, &context)
    let isDirectory = found.object.kind == .directory
    found.end(&context)
    return isDirectory
}

private func create(
    _ entry: borrowing ArchiveEntry, _ name: RawSpan, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    let made: Use<Vnode>
    switch entry.kind {
    case .directory:
        made = try createDirectory(from: nil, name, mode: entry.mode, caller, &context)
    case .file:
        made = try openOrCreate(from: nil, name, mode: entry.mode, .exclusive, caller, &context).take()
    case .symbolicLink:
        made = try createSymbolicLink(to: entry.linkText, from: nil, name, caller, &context)
    case .hardLink:
        return try makeHardLink(entry, name, caller, &context)
    case .characterDevice:
        // Stock's `makedev`.
        let major = UInt64(entry.major), minor = UInt64(entry.minor)
        let device = (major & 0xffff_ff00) << 32 | (major & 0xff) << 8 | (minor & 0xff00) << 24 | (minor & 0xffff_00ff)
        made = try createNode(.characterDevice(device), from: nil, name, mode: entry.mode, caller, &context)
    case .fifo:
        made = try createNode(.fifo, from: nil, name, mode: entry.mode, caller, &context)
    case .blockDevice:
        // FreeBSD has none.
        log("  root: a block device is left out")
        return
    }
    do throws(Failure) {
        if entry.kind == .file { try fill(made, entry.data, &context) }
        try setAttributes(made, entry, caller, &context)
    } catch {
        made.end(&context)
        throw error
    }
    made.end(&context)
}

/// Not inlined: its buffer and `make`'s would be two on the stack of every entry.
@inline(never) private func makeHardLink(
    _ entry: borrowing ArchiveEntry, _ name: RawSpan, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    var buffer = InlineArray<1024, UInt8>(repeating: 0)
    let count: Int
    do throws(RootError) { count = try path(entry, &buffer, ofTarget: true) } catch { throw .errno(.EINVAL) }
    try createLink(from: nil, buffer.span.bytes.extracting(0..<count), to: nil, name, .none, caller, &context)
}

/// A step under a vnode's lock, in the write section, as often as it asks to be made again.
/// A call waits so for memory; at boot there is nothing to wait for for ever.
private func changing(
    _ vnode: borrowing Use<Vnode>, _ context: inout Sleepable,
    _ body: (inout LockedVnode, inout Sleepable) throws(Refusal) -> Void
) throws(Failure) {
    let mount = vnode.object.mount.share()
    for _ in 0..<100 {
        do throws(Refusal) {
            try mount.object.withWrites(&context) { (context) throws(Refusal) in
                try vnode.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                    try body(&locked, &context)
                }
            }
            return
        } catch {
            if case .errno(let errno) = error { throw .errno(errno) }
        }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
    }
    throw .errno(.ENOMEM)
}

/// A new file's bytes, through the calls that `write` uses.
@inline(never) private func fill(_ file: borrowing Use<Vnode>, _ data: RawSpan, _ context: inout Sleepable)
    throws(Failure) {
    // Small, as it is on the stack while the filesystem is called.
    var chunk = InlineArray<512, UInt8>(repeating: 0)
    var offset = 0
    while offset < data.byteCount {
        let count = min(chunk.count, data.byteCount - offset)
        for index in 0..<count { chunk[index] = data.load(fromByteOffset: offset + index, as: UInt8.self) }
        var span = chunk.mutableSpan
        var all = span.mutableBytes
        var part = all._mutatingExtracting(0..<count)
        var mover = DataMover(&part)
        while mover.remaining > 0 {
            try changing(file, &context) { (locked, context) throws(Refusal) in
                try locked.write(at: UInt64(offset + mover.moved), &mover, &context)
            }
        }
        offset += count
    }
}

/// What the archive says of a file, over what its making gave it.
private func setAttributes(
    _ file: borrowing Use<Vnode>, _ entry: borrowing ArchiveEntry, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) {
    var change = StatusChange()
    change.mode = entry.mode
    change.owner = entry.user
    change.group = entry.group
    change.accessed = Timestamp(seconds: entry.accessed.seconds, nanoseconds: entry.accessed.nanoseconds)
    change.modified = Timestamp(seconds: entry.modified.seconds, nanoseconds: entry.modified.nanoseconds)
    try changing(file, &context) { (locked, context) throws(Refusal) in
        let attributes = try locked.attributes()
        let token: Authorized<Access<VnodeAttributes>>
        do throws(Errno) {
            token = try authorize(.access(.administer), caller.credential.object, on: attributes)
        } catch {
            throw .errno(error)
        }
        try locked.setStatus(change, token, &context)
    }
}

@inline(never) private func setDirectory(
    _ entry: borrowing ArchiveEntry, _ number: Int, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(RootError) {
    var buffer = InlineArray<1024, UInt8>(repeating: 0)
    let count = try path(entry, &buffer)
    let top: StaticString = "."
    do throws(Failure) {
        let directory: Use<Vnode>
        if count == 0 {
            directory = try walk(from: nil, top.bytes, .none, caller, &context)
        } else {
            directory = try walk(from: nil, buffer.span.bytes.extracting(0..<count), .noFollow, caller, &context)
        }
        // A later entry may have put something else there.
        do throws(Failure) {
            if directory.object.kind == .directory { try setAttributes(directory, entry, caller, &context) }
        } catch {
            directory.end(&context)
            throw error
        }
        directory.end(&context)
    } catch {
        guard case .errno(let errno) = error else { throw .entry(number, .EINTR) }
        throw .entry(number, errno)
    }
}
