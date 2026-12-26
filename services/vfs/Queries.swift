// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// What `__getcwd`, `statfs`, `getfsstat` and `revoke` ask. No name of a file is kept, so the
// path of a directory is found by going up: `..`, and the name there that has its number.

/// The end of `path` is the answer: from `start`, without a zero.
public struct FullPath: ~Copyable {
    private var buffer: Table<Scratch>
    public private(set) var start = longestPath

    init() throws(Failure) { buffer = try makeScratch() }

    /// Lends the path.
    public borrowing func withBytes<R, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        try body(buffer[0].span.bytes.extracting(start..<longestPath))
    }

    public var count: Int { longestPath - start }

    /// `/` and `name` in front. `ENOMEM`, stock's answer when a path does not fit.
    fileprivate mutating func prepend(_ name: RawSpan) throws(Errno) {
        let count = name.byteCount
        if count + 1 > start { throw .ENOMEM }
        start -= count + 1
        buffer[0][start] = 0x2f
        for index in 0..<count { buffer[0][start + 1 + index] = name.byte(index) }
    }

    fileprivate mutating func finish() throws(Errno) {
        if count == 0 { try prepend(RawSpan()) }
    }
}

private func isSameFile(_ one: borrowing Use<Vnode>, _ other: borrowing Use<Vnode>) -> Bool {
    one.object.id == other.object.id && one.object.mount.address == other.object.mount.address
}

/// The name in `directory` of the entry with the number `id`, put in front of `path`.
/// `ENOENT`.
@inline(never) private func prependName(
    of id: UInt64, in directory: borrowing Use<Vnode>, _ path: inout FullPath, _ context: inout Sleepable
) throws(Failure) {
    var buffer = try makeScratch()
    var cookie: UInt64 = 0
    while true {
        var used = 0, isAtEnd = false
        try retrying(&context) { (context) throws(Refusal) in
            try directory.object.withShared(&context) { (locked, context) throws(Refusal) in
                var elements = buffer[0].mutableSpan
                var entries = DirectoryEntries(elements.mutableBytes, stockLimit: .max)
                isAtEnd = try locked.readDirectory(from: cookie, &entries, &context)
                used = entries.used
            }
        }
        var found = false
        var failure: Errno? = nil
        DirectoryEntries.forEach(in: buffer[0].span.bytes.extracting(0..<used)) { name, number, _, next in
            cookie = next
            if found || number != id || isDot(name) { return }
            found = true
            do throws(Errno) { try path.prepend(name) } catch { failure = error }
        }
        if let failure { throw .errno(failure) }
        if found { return }
        if isAtEnd || used == 0 { throw .errno(.ENOENT) }
        try lookAtSignals(&context)
    }
}

private func isDot(_ name: RawSpan) -> Bool {
    name.byteCount <= 2 && name.byte(0) == 0x2e && name.byte(name.byteCount - 1) == 0x2e
}

/// The number of the directory above, in the same mount.
private func numberAbove(_ directory: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Failure) -> UInt64 {
    try retrying(&context) { (context) throws(Refusal) -> UInt64 in
        try directory.object.withShared(&context) { (locked, context) throws(Refusal) in
            let dots: StaticString = ".."
            return try locked.lookupUnasked(Name(checked: dots.bytes), &context)
        }
    }
}

private func vnode(
    _ id: UInt64, of directory: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    try retrying(&context) { (context) throws(Refusal) -> Use<Vnode> in
        try directory.object.mount.object.vnode(id, .none, &context)
    }
}

/// From `directory`, whose use ends here, up to `root`, or with nil to the top of all.
private func climb(
    _ directory: consuming Use<Vnode>, to root: borrowing Use<Vnode>?, _ path: inout FullPath,
    _ context: inout Sleepable
) throws(Failure) {
    var current: Use<Vnode>? = directory
    var failure: Failure? = nil
    do throws(Failure) {
        while try climbOne(&current, to: root, &path, &context) {}
    } catch {
        failure = error
    }
    current.take()?.end(&context)
    if let failure { throw failure }
}

/// One name further up. False at the top.
@inline(never) private func climbOne(
    _ current: inout Use<Vnode>?, to root: borrowing Use<Vnode>?, _ path: inout FullPath, _ context: inout Sleepable
) throws(Failure) -> Bool {
    guard let here = current.take() else { return false }
    switch root {
    case .some(let root):
        if isSameFile(here, root) {
            current = consume here
            return false
        }
    case .none: break
    }
    // The root of a mount is what it covers, one level down.
    if here.object.id == here.object.mount.object.rootId {
        let mount = here.object.mount.share()
        guard let covered = coveredDirectory(of: mount, &context) else {
            current = consume here
            return false
        }
        here.end(&context)
        current = consume covered
        return true
    }
    let id = here.object.id
    var above: Use<Vnode>? = nil
    do throws(Failure) {
        let number = try numberAbove(here, &context)
        if number == id { throw .errno(.ENOENT) }
        above = try vnode(number, of: here, &context)
    } catch {
        here.end(&context)
        throw error
    }
    here.end(&context)
    var failure: Failure? = nil
    switch above {
    case .some(let parent):
        do throws(Failure) { try prependName(of: id, in: parent, &path, &context) } catch { failure = error }
    case .none: break
    }
    current = above.take()
    if let failure { throw failure }
    return true
}

/// `__getcwd`: the path of the working directory from the caller's root. `ENOENT` when it,
/// or one above it, is removed.
public func currentPath(
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> FullPath {
    var current: Use<Vnode>? = caller.directories.object.current(&context)
    var root: Use<Vnode>? = caller.directories.object.root(&context)
    var path: FullPath
    do throws(Failure) {
        path = try FullPath()
    } catch {
        root.take()?.end(&context)
        current.take()?.end(&context)
        throw error
    }
    var failure: Failure? = nil
    do throws(Failure) {
        // Removed, it has no links, and its number is in no directory.
        var links: UInt64 = 0
        switch current {
        case .some(let current): links = UInt64(try statusOf(current, &context).links)
        case .none: break
        }
        if links == 0 { throw .errno(.ENOENT) }
        if let start = current.take() { try climb(start, to: root, &path, &context) }
        do throws(Errno) { try path.finish() } catch { throw .errno(error) }
    } catch {
        failure = error
    }
    current.take()?.end(&context)
    root.take()?.end(&context)
    if let failure { throw failure }
    return path
}

// MARK: Mounts

/// What `statfs` tells of one mount.
public struct MountStatistics: BitwiseCopyable {
    public var volume = VolumeStatistics(blockSize: 0, transferSize: 0, blocks: 0, free: 0, available: 0, nodes: 0,
                                         freeNodes: 0)
    public var number: UInt64 = 0
    public var type: StaticString = ""
    public var isReadOnly = false
    /// Stock's `MNT_LOCAL`, which its `devfs` does not set.
    public var isLocal = true
    /// Mounted nowhere: the root filesystem.
    public var isRoot = false
    public var nameLength: Int64 = 0
}

public func statisticsOf(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) throws(Failure) -> MountStatistics {
    var made = MountStatistics()
    let functions = mount.object.type.object.functions
    try retrying(&context) { (context) throws(Refusal) in
        var nothing: Void = (), more: Void = ()
        made.volume = try functions.statistics(mount.object, &nothing, &more, &context)
    }
    made.number = mount.object.number
    made.type = mount.object.type.object.name
    made.isLocal = !(made.type.utf8CodeUnitCount == 5 && made.type.bytes.load(fromByteOffset: 0, as: UInt8.self) == 0x64)
    made.isReadOnly = mount.object.isReadOnly(&context)
    let covered = coveredDirectory(of: mount, &context)
    switch consume covered {
    case .some(let directory): directory.end(&context)
    case .none: made.isRoot = true
    }
    return made
}

/// The path of the directory that a mount is on, from the top: `/` for the root filesystem.
public func mountPath(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) throws(Failure) -> FullPath {
    var path = try FullPath()
    if let directory = coveredDirectory(of: mount, &context) {
        try climb(directory, to: nil, &path, &context)
    }
    do throws(Errno) { try path.finish() } catch { throw .errno(error) }
    return path
}

public func mountCount(_ context: inout Sleepable) -> Int {
    var before = UInt64.max, count = 0
    while let _ = mountTable.value.next(before: &before, &context) { count += 1 }
    return count
}

/// The mount at `index`, the oldest first, as stock's list. Nil past the last.
public func mount(at index: Int, _ context: inout Sleepable) -> Ref<Mount>? {
    var skip = mountCount(&context) - 1 - index
    if skip < 0 { return nil }
    var before = UInt64.max
    while let mount = mountTable.value.next(before: &before, &context) {
        if skip == 0 { return mount }
        skip -= 1
    }
    return nil
}

/// `sync`: every filesystem is asked. Nothing is told of what fails, as on stock.
public func synchroniseEverything(_ context: inout Sleepable) {
    var before = UInt64.max
    while let mount = mountTable.value.next(before: &before, &context) {
        let functions = mount.object.type.object.functions
        do throws(Failure) {
            try retrying(&context) { (context) throws(Refusal) in
                var nothing: Void = (), more: Void = ()
                try functions.synchroniseAll(mount.object, &nothing, &more, &context)
            }
        } catch {
            log("vfs: sync: a filesystem was not written out")
        }
    }
}

/// Whether this is the root of its filesystem, for stock's `SFBSD_MNTPOINT`.
public func isMountRoot(_ node: borrowing Use<Vnode>) -> Bool {
    node.object.id == node.object.mount.object.rootId
}

// MARK: Devices

/// The number of the terminal whose node this is, for `revoke` and `pathconf`. Nil for
/// another device.
public func terminalNumber(
    of node: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Failure) -> UInt64? {
    try retrying(&context) { (context) throws(Refusal) -> UInt64? in
        try node.object.withShared(&context) { (locked, _) throws(Refusal) in try locked.device()?.terminalNumber }
    }
}

/// The root of what is mounted on top of a directory, or nil when nothing is: stock's
/// `fchdir` goes there.
public func mountedRoot(
    on directory: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Failure) -> Use<Vnode>? {
    try retrying(&context) { (context) throws(Refusal) -> Use<Vnode>? in
        try crossMounts(at: directory, &context)
    }
}
