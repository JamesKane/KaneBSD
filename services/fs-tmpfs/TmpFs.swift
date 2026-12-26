// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Maps
import Security
import Vfs

/// A filesystem in memory, by stock's behaviour (docs/lld/vnode-layer.md, devfs and tmpfs).
enum TmpFs: FileSystem {
    struct Node: ~Copyable {
        let file: Ref<TmpNode>
        // As `Volume`'s.
        deinit {}
    }
    typealias Content = Node

    static var name: StaticString { "tmpfs" }

    /// Stock's first number.
    static var rootNumber: UInt64 { 2 }
    static var mostLinks: UInt32 { UInt32(Int32.max) }

    // MARK: Life

    static func node(_ mount: borrowing Mount, _ volume: borrowing Volume, _ id: UInt64, _ context: inout Sleepable)
        throws(Refusal) -> NewVnode<Node> {
        guard let file = volume.find(id) else { throw .errno(.ENOENT) }
        let kind = file.object.kind
        return NewVnode(kind, Node(file: file))
    }

    static func needsLastUse(_ file: borrowing Locked<Self>) -> Bool {
        file.node.file.object.attributes.links == 0
    }

    static func lastUse(_ file: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) -> Fate {
        file.node.file.object.attributes.links == 0 ? .reclaim : .keep
    }

    static func reclaim(_ file: inout Locked<Self>, _ context: inout Sleepable) {
        if file.node.file.object.attributes.links == 0 { file.volume.destroy(file.node.file.object.id, &context) }
    }

    static func root(_ volume: borrowing Volume) -> UInt64 { rootNumber }

    static func unmount(_ volume: borrowing Volume, _ context: inout Sleepable) {
        while let id = volume.firstFile() { volume.destroy(id, &context) }
    }

    // MARK: Looking

    /// The number of the file with this name. `ENOENT`.
    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _ context: inout Sleepable)
        throws(Refusal) -> UInt64 {
        let id: UInt64 = directory.node.file.object.withState { state in
            // A removed directory has nothing in it, not even `..`.
            if state.attributes.links == 0 { return 0 }
            if name.isParent { return state.attributes.parent }
            return state.directory.find(name.bytes)?.id ?? 0
        }
        if id == 0 { throw .errno(.ENOENT) }
        return id
    }

    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes {
        let attributes = file.node.file.object.attributes
        return FileAttributes(owner: attributes.user, group: attributes.group, mode: attributes.mode,
                              isDirectory: file.node.file.object.kind == .directory)
    }

    static func memory(_ file: borrowing Locked<Self>) throws(Refusal) -> Ref<MemoryObject>? {
        let node = file.node.file.share()
        switch node.object.object {
        case .some(let object): return object.share()
        case .none: return nil
        }
    }

    static func status(_ file: borrowing Locked<Self>, _ context: inout Sleepable) throws(Refusal) -> FileStatus {
        let node = file.node.file.share()
        let (attributes, entries) = node.object.withState { ($0.attributes, $0.directory.count) }
        var size = attributes.size
        // Stock's size of a directory: its `struct tmpfs_dirent`s, of 64 bytes.
        if node.object.kind == .directory { size = 64 * UInt64(entries) }
        let bytes = node.object.kind == .file ? attributes.pages * pageBytes : size
        var status = FileStatus(node.object.kind, mode: attributes.mode, links: UInt64(attributes.links),
                                owner: attributes.user, group: attributes.group, id: node.object.id,
                                volume: file.vnode.mount.object.number, size: size, blocks: bytes / 512,
                                blockSize: UInt32(pageBytes))
        status.device = node.object.device
        status.flags = attributes.flags
        status.accessed = attributes.accessed
        status.modified = attributes.modified
        status.changed = attributes.changed
        status.born = attributes.born
        return status
    }

    static func readLink(_ link: borrowing Locked<Self>, _ into: inout MutableRawSpan, _ context: inout Sleepable)
        throws(Refusal) -> Int {
        let node = link.node.file.share()
        if node.object.kind != .link { throw .errno(.EINVAL) }
        let count = min(node.object.text.count, into.byteCount)
        for index in 0..<count { into.storeBytes(of: node.object.text[index], toByteOffset: index, as: UInt8.self) }
        node.object.change { $0.accessed = currentTime() }
        return count
    }

    static func limit(_ file: borrowing Locked<Self>, _ limit: PathLimit) throws(Refusal) -> Int64 {
        switch limit {
        case .links: return Int64(mostLinks)
        case .nameLength: return Int64(Name.longest)
        case .symbolicLinkLength: return 1024
        case .fileSizeBits: return 64
        case .minimumHole: return Int64(pageBytes)
        case .timestampResolution: return 1
        case .chownRestricted, .noTruncation, .synchronisedWrites, .hiddenAndSystemFlags, .noCache: return 1
        case .macLabels: return 0
        // Stock's `PIPE_BUF`.
        case .pipeBuffer:
            let kind = file.node.file.object.kind
            if kind != .directory && kind != .fifo { throw .errno(.EINVAL) }
            return 512
        case .lineLength, .inputLength, .disabledCharacter: throw .errno(.EINVAL)
        }
    }

    static func statistics(_ volume: borrowing Volume, _ context: inout Sleepable) throws(Refusal)
        -> VolumeStatistics {
        let frames = frameCounts()
        let (used, nodes) = volume.withTotals { (volume.used($0), $0.nodes) }
        let blocks = volume.pagesMax != .max ? volume.pagesMax : used + frames.free + frames.cached
        let free = blocks > used ? blocks - used : 0
        return VolumeStatistics(
            blockSize: pageBytes, transferSize: pageBytes, blocks: blocks, free: free, available: Int64(free),
            nodes: volume.nodesMax, freeNodes: Int64(volume.nodesMax > nodes ? volume.nodesMax - nodes : 0))
    }

    // MARK: Directories

    static func readDirectory(_ directory: borrowing Locked<Self>, from cookie: UInt64,
                                     _ entries: inout DirectoryEntries, _ context: inout Sleepable)
        throws(Refusal) -> Bool {
        let node = directory.node.file.share()
        let attributes = node.object.attributes
        var cookie = cookie
        node.object.change { $0.accessed = currentTime() }
        // `.` is at 0 and `..` at 1. The others are far above.
        if cookie == 0 {
            let dot: StaticString = "."
            if !entries.add(dot.bytes, id: node.object.id, .directory, next: 1) { return false }
            cookie = 1
        }
        if cookie == 1 {
            // As stock, of a directory that has been removed.
            if attributes.links == 0 { throw .errno(.ENOENT) }
            let dots: StaticString = ".."
            if !entries.add(dots.bytes, id: attributes.parent, .directory, next: 2) { return false }
            cookie = 2
        }
        while true {
            guard let next = node.object.withState({ $0.directory.entry(atOrAfter: cookie) }) else { return true }
            guard let kind = VnodeKind(rawValue: next.entry.kind) else { panic("tmpfs: an entry of no kind") }
            if !entries.add(next.entry.name, id: next.entry.id, kind, next: next.cookie + 1) { return false }
            cookie = next.cookie + 1
        }
    }

    static func find(_ directory: inout Locked<Self>, _ name: Name, for purpose: Purpose,
                            _ context: inout Sleepable) throws(Refusal) -> Found {
        var isRemoved = false
        let found = directory.node.file.object.withState { state in
            isRemoved = state.attributes.links == 0
            return state.directory.find(name.bytes)
        }
        if isRemoved { throw .errno(.ENOENT) }
        guard let found else { return .absent(Place(0)) }
        return .found(found.id, Place(found.cookie))
    }

    /// An immutable directory's names stay as they are.
    static func mayEnter(_ directory: borrowing TmpNode) throws(Refusal) {
        let attributes = directory.attributes
        if attributes.links == 0 { throw .errno(.ENOENT) }
        if attributes.isImmutable { throw .errno(.EPERM) }
    }

    /// An entry gets into a directory, with a spare that the caller has.
    @inline(never) static func enter(
        _ directory: borrowing TmpNode, _ name: RawSpan, _ id: UInt64, _ kind: VnodeKind,
        _ spares: inout SpareNodes<Dirent>
    ) {
        let entry = Dirent(id: id, kind: kind.rawValue, name: name)
        directory.withState { state in
            state.directory.insert(entry, &spares)
            state.attributes.touchModified()
            if kind == .directory { state.attributes.links += 1 }
        }
    }

    /// The entry at `cookie` leaves its directory, to `removed`.
    static func leave(
        _ directory: borrowing TmpNode, _ cookie: UInt64, _ kind: VnodeKind, into removed: inout RemovedEntries<Dirent>
    ) {
        directory.withState { state in
            if !state.directory.remove(cookie, into: &removed) { panic("tmpfs: a name that is not there is removed") }
            state.attributes.touchModified()
            if kind == .directory { state.attributes.links -= 1 }
        }
    }

    // MARK: Changes

    /// Makes a file, a directory, a fifo, a socket or a device's file, with its name, and
    /// its vnode. All that can fail comes first.
    private static func make(
        _ directory: inout Locked<Self>, _ name: borrowing Name, _ new: NewNode, _ text: RawSpan,
        _ context: inout Sleepable
    ) throws(Refusal) -> Use<Vnode> {
        let above = directory.node.file.share()
        try mayEnter(above.object)
        if new.kind == .directory && above.object.attributes.links >= mostLinks { throw .errno(.EMLINK) }
        var spares: SpareNodes<Dirent>
        do throws(Errno) { spares = try SpareNodes<Dirent>(1) } catch { throw .errno(.ENOSPC) }
        var file = NewFile(kind: new.kind, mode: new.mode, user: new.owner, group: new.group)
        file.device = new.device
        if new.kind == .directory { file.parent = above.object.id }
        let node = try directory.volume.newNode(file, text)
        let id = node.object.id
        let use: Use<Vnode>
        do throws(Refusal) {
            use = try directory.vnode.mount.object.make(
                TmpFs.self, id, NewVnode(new.kind, Node(file: node.share())), &context
            ) { _, _ in }
        } catch {
            directory.volume.destroy(id, &context)
            throw error
        }
        enter(above.object, name.bytes, id, new.kind, &spares)
        return use
    }

    static func create(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ new: NewNode,
                              _ context: inout Sleepable) throws(Refusal) -> Use<Vnode> {
        try make(&directory, name, new, RawSpan(), &context)
    }

    static func makeLink(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ new: NewNode,
                                text: RawSpan, _ context: inout Sleepable) throws(Refusal) -> Use<Vnode> {
        try make(&directory, name, new, text, &context)
    }

    static func link(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place,
                            _ file: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) {
        let above = directory.node.file.share(), node = file.node.file.share()
        try mayEnter(above.object)
        let attributes = node.object.attributes
        // A file without a name gets none again.
        if attributes.links == 0 { throw .errno(.ENOENT) }
        if attributes.links >= mostLinks { throw .errno(.EMLINK) }
        if attributes.isImmutable || attributes.isAppendOnly { throw .errno(.EPERM) }
        var spares: SpareNodes<Dirent>
        do throws(Errno) { spares = try SpareNodes<Dirent>(1) } catch { throw .errno(.ENOSPC) }
        node.object.change {
            $0.links += 1
            $0.touchChanged()
        }
        enter(above.object, name.bytes, node.object.id, node.object.kind, &spares)
    }

    static func remove(_ directory: inout Locked<Self>, _ name: Name, at place: consuming Place,
                              _ file: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) {
        let above = directory.node.file.share(), node = file.node.file.share()
        let attributes = above.object.attributes
        if node.object.attributes.keepsItsName || attributes.isAppendOnly || attributes.isImmutable {
            throw .errno(.EPERM)
        }
        var removed = RemovedEntries<Dirent>()
        leave(above.object, place.first, node.object.kind, into: &removed)
        node.object.change {
            $0.links -= 1
            $0.touchChanged()
        }
    }

    static func removeDirectory(_ parent: inout Locked<Self>, _ name: Name, at place: consuming Place,
                                       _ directory: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) {
        let above = parent.node.file.share(), node = directory.node.file.share()
        if node.object.withState({ $0.directory.count }) != 0 { throw .errno(.ENOTEMPTY) }
        let attributes = above.object.attributes
        if node.object.attributes.keepsItsName || attributes.isAppendOnly || attributes.isImmutable {
            throw .errno(.EPERM)
        }
        var removed = RemovedEntries<Dirent>()
        leave(above.object, place.first, .directory, into: &removed)
        node.object.change {
            $0.links = 0
            $0.parent = 0
            $0.touchModified()
        }
    }

    static func setStatus(_ file: inout Locked<Self>, _ change: StatusChange, _ context: inout Sleepable)
        throws(Refusal) {
        let node = file.node.file.share()
        let attributes = node.object.attributes
        if let flags = change.flags, flags & ~FileFlags.known != 0 { throw .errno(.EOPNOTSUPP) }
        let isMore = change.mode != nil || change.owner != nil || change.group != nil || change.accessed != nil
            || change.modified != nil || change.born != nil
        if isMore && (attributes.isImmutable || attributes.isAppendOnly) { throw .errno(.EPERM) }
        node.object.change { attributes in
            if let mode = change.mode { attributes.mode = mode & 0o7777 }
            if let owner = change.owner { attributes.user = owner }
            if let group = change.group { attributes.group = group }
            if let flags = change.flags { attributes.flags = flags }
            if let accessed = change.accessed { attributes.accessed = accessed }
            if let modified = change.modified { attributes.modified = modified }
            if let born = change.born { attributes.born = born }
            attributes.touchChanged()
        }
    }
}
