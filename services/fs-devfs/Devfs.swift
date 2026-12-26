// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Vfs

/// `devfs`, by stock's behaviour (docs/lld/vnode-layer.md, devfs and tmpfs): a tree in
/// memory for each mount, rendered from the list of what is published (`Nodes.swift`). A
/// node's number is its entry's place and one. What `chmod` and `chown` change is the
/// mount's own.
enum DevFs: FileSystem {
    struct Node: ~Copyable {
        let node: Ref<DevNode>
        // As `Volume`'s.
        deinit {}
    }
    typealias Content = Node

    struct Volume: ~Copyable {
        /// The nodes that have been looked at. They keep what has been changed, and go with
        /// the mount.
        let nodes: SpinLock<Nodes>
        deinit {}
    }

    struct Nodes: ~Copyable {
        var table: Table<Ref<DevNode>?>
    }

    static var name: StaticString { "devfs" }

    /// The root is place 0.
    static var rootNumber: UInt64 { 1 }

    // MARK: Life

    static func node(_ mount: borrowing Mount, _ volume: borrowing Volume, _ id: UInt64, _ context: inout Sleepable)
        throws(Refusal) -> NewVnode<Node> {
        let node = try find(volume, place: Int(truncatingIfNeeded: id &- 1), &context)
        let kind = node.object.kind
        return NewVnode(kind, Node(node: node))
    }

    /// The mount's node of the entry at `place`, made at the first look.
    static func find(_ volume: borrowing Volume, place: Int, _ context: inout Sleepable) throws(Refusal) -> Ref<DevNode> {
        guard let published = entry(place, &context) else { throw .errno(.ENOENT) }
        let known = volume.nodes.withLock(&context) { nodes, _ in nodes.table[place]?.share() }
        if let known { return known }
        guard let made = Ref(DevNode(place: place, published, born: currentTime())) else { throw .errno(.ENOMEM) }
        // Another may have made it meanwhile.
        var spare: Ref<DevNode>? = made.share()
        volume.nodes.withLock(&context) { nodes, _ in
            if nodes.table[place] == nil { nodes.table[place] = spare.take() }
        }
        guard let found = volume.nodes.withLock(&context, { nodes, _ in nodes.table[place]?.share() }) else {
            panic("devfs: a node is gone")
        }
        return found
    }

    static func root(_ volume: borrowing Volume) -> UInt64 { rootNumber }
    static func unmount(_ volume: borrowing Volume, _ context: inout Sleepable) {}

    // MARK: Looking

    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _ context: inout Sleepable)
        throws(Refusal) -> UInt64 {
        let here = directory.node.node.object.place
        if name.isParent {
            guard let published = entry(here, &context) else { throw .errno(.ENOENT) }
            return UInt64(published.directory) + 1
        }
        guard let place = findEntry(here, name.bytes, &context) else { throw .errno(.ENOENT) }
        return UInt64(place) + 1
    }

    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes {
        let meta = file.node.node.object.meta
        return FileAttributes(owner: meta.owner, group: meta.group, mode: meta.mode,
                              isDirectory: file.node.node.object.kind == .directory)
    }

    static func status(_ file: borrowing Locked<Self>, _ context: inout Sleepable) throws(Refusal) -> FileStatus {
        let node = file.node.node.share()
        let meta = node.object.meta
        var links: UInt64 = 1
        var size: UInt64 = 0, blocks: UInt64 = 0
        switch node.object.published.kind {
        case .directory:
            // `.`, its name, and the `..` of each directory in it.
            links = 2 + UInt64(subdirectories(of: node.object.place, &context))
            (size, blocks) = (512, 1)
        case .link(let text): size = UInt64(text.utf8CodeUnitCount)
        case .device: break
        }
        var status = FileStatus(node.object.kind, mode: meta.mode, links: links, owner: meta.owner, group: meta.group,
                                id: UInt64(node.object.place) + 1, volume: file.vnode.mount.object.number, size: size,
                                blocks: blocks, blockSize: 512)
        if case .device = node.object.published.kind { status.device = UInt64(node.object.place) + 1 }
        status.accessed = meta.accessed
        status.modified = meta.modified
        status.changed = meta.changed
        status.born = meta.born
        return status
    }

    static func readLink(_ link: borrowing Locked<Self>, _ into: inout MutableRawSpan, _ context: inout Sleepable)
        throws(Refusal) -> Int {
        guard case .link(let text) = link.node.node.object.published.kind else { throw .errno(.EINVAL) }
        let bytes = text.bytes
        let count = min(bytes.byteCount, into.byteCount)
        for index in 0..<count {
            into.storeBytes(of: bytes.load(fromByteOffset: index, as: UInt8.self), toByteOffset: index, as: UInt8.self)
        }
        return count
    }

    /// A device's file has its own body, and nothing else here has data.
    static func read(_ file: borrowing Locked<Self>, at: UInt64, _ data: inout DataMover, _ context: inout Sleepable)
        throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }

    static func device(_ file: borrowing Locked<Self>) throws(Refusal) -> DeviceOpener? {
        guard case .device(let opener) = file.node.node.object.published.kind else { return nil }
        return opener
    }

    static func limit(_ file: borrowing Locked<Self>, _ limit: PathLimit) throws(Refusal) -> Int64 {
        switch limit {
        case .links: return Int64(Int32.max)
        case .nameLength: return Int64(Name.longest)
        case .symbolicLinkLength: return 1024
        case .fileSizeBits: return 64
        case .chownRestricted, .macLabels: return 1
        case .hiddenAndSystemFlags, .noCache: return 0
        // Stock's `MAX_CANON`, `MAX_INPUT` and `_POSIX_VDISABLE`.
        case .lineLength, .inputLength, .disabledCharacter:
            guard case .device(let opener) = file.node.node.object.published.kind, opener.isTerminal else {
                throw .errno(.EINVAL)
            }
            return 255
        case .minimumHole, .timestampResolution, .noTruncation, .synchronisedWrites, .pipeBuffer:
            throw .errno(.EINVAL)
        }
    }

    static func statistics(_ volume: borrowing Volume, _ context: inout Sleepable) throws(Refusal)
        -> VolumeStatistics {
        VolumeStatistics(blockSize: 512, transferSize: 512, blocks: 2, free: 2, available: 2, nodes: 0, freeNodes: 0)
    }

    // MARK: Directories

    static func readDirectory(_ directory: borrowing Locked<Self>, from cookie: UInt64,
                              _ entries: inout DirectoryEntries, _ context: inout Sleepable) throws(Refusal) -> Bool {
        let here = directory.node.node.object.place
        var cookie = cookie
        // `.` is at 0 and `..` at 1. An entry's cookie is its place and two.
        if cookie == 0 {
            let dot: StaticString = "."
            if !entries.add(dot.bytes, id: UInt64(here) + 1, .directory, next: 1) { return false }
            cookie = 1
        }
        if cookie == 1 {
            guard let published = entry(here, &context) else { throw .errno(.ENOENT) }
            let dots: StaticString = ".."
            if !entries.add(dots.bytes, id: UInt64(published.directory) + 1, .directory, next: 2) { return false }
            cookie = 2
        }
        while true {
            let from = Int(truncatingIfNeeded: min(cookie &- 2, UInt64(mostEntries)))
            guard let next = entryAfter(from, in: here, &context) else { return true }
            let kind = DevNode.kind(of: next.entry.kind)
            if !entries.add(next.entry.name.bytes, id: UInt64(next.place) + 1, kind, next: UInt64(next.place) + 3) {
                return false
            }
            cookie = UInt64(next.place) + 3
        }
    }

    /// Only for `open` with `O_CREAT` of a name that is there, as a shell's `>/dev/null`:
    /// nothing is made or removed here, so `create` and the rest answer `EOPNOTSUPP`.
    static func find(_ directory: inout Locked<Self>, _ name: Name, for purpose: Purpose,
                     _ context: inout Sleepable) throws(Refusal) -> Found {
        guard let place = findEntry(directory.node.node.object.place, name.bytes, &context) else {
            return .absent(Place(0))
        }
        return .found(UInt64(place) + 1, Place(0))
    }

    // MARK: Changes

    static func setStatus(_ file: inout Locked<Self>, _ change: StatusChange, _ context: inout Sleepable)
        throws(Refusal) {
        // Stock: there are no flags.
        if let flags = change.flags, flags != 0 { throw .errno(.EINVAL) }
        file.node.node.object.change { meta in
            if let mode = change.mode { meta.mode = mode & 0o7777 }
            if let owner = change.owner { meta.owner = owner }
            if let group = change.group { meta.group = group }
            if let accessed = change.accessed { meta.accessed = accessed }
            if let modified = change.modified { meta.modified = modified }
            meta.changed = currentTime()
        }
    }

    /// Stock's truncation of a device does nothing, and succeeds.
    static func truncate(_ file: inout Locked<Self>, to size: UInt64, _ context: inout Sleepable) throws(Refusal) {}
}

/// What a mount keeps of a node: what may be changed, and what was published.
struct DevNode: Counted, ~Copyable {
    struct Meta: BitwiseCopyable {
        var mode: UInt16
        var owner: UInt32
        var group: UInt32
        var accessed, modified, changed, born: Timestamp
    }

    let references = RefCount()
    let place: Int
    let published: DevfsEntry
    private let state: SpinLock<Meta>

    init(place: Int, _ published: DevfsEntry, born: Timestamp) {
        self.place = place
        self.published = published
        state = SpinLock(Meta(mode: published.mode, owner: published.owner, group: published.group, accessed: born,
                              modified: born, changed: born, born: born))
    }

    static func kind(of published: DevfsKind) -> VnodeKind {
        switch published {
        case .directory: .directory
        case .device: .characterDevice
        case .link: .link
        }
    }

    var kind: VnodeKind { Self.kind(of: published.kind) }

    var meta: Meta { withInterruptsMasked { masked in state.withLock(&masked) { meta, _ in meta } } }

    borrowing func change(_ body: (inout Meta) -> Void) {
        withInterruptsMasked { masked in state.withLock(&masked) { meta, _ in body(&meta) } }
    }
}

/// Time since boot: the kernel has no clock of the day yet.
func currentTime() -> Timestamp {
    let nanoseconds = now().nanoseconds
    return Timestamp(seconds: Int64(nanoseconds / 1_000_000_000), nanoseconds: UInt32(nanoseconds % 1_000_000_000))
}

/// Mounts a new `devfs` on `directory`, whose use becomes the mount's or ends here.
public func mountDevfs(
    on directory: consuming Use<Vnode>?, number: UInt64, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    var directory: Use<Vnode>? = directory
    do throws(Errno) {
        let mount = try newMount(number)
        return try addMount(mount, on: directory.take(), &context)
    } catch {
        directory.take()?.end(&context)
        throw error
    }
}

private func newMount(_ number: UInt64) throws(Errno) -> Mount {
    var table = try Table<Ref<DevNode>?>(capacity: mostEntries)
    for _ in 0..<mostEntries { try table.append(nil) }
    let volume = DevFs.Volume(nodes: SpinLock(DevFs.Nodes(table: table), rank: .object))
    guard let type = Ref(FileSystemType(DevFs.self)) else { throw .ENOMEM }
    return try Mount(DevFs.self, type, volume, number: number)
}

/// The root directory of a `devfs`.
public func devfsRoot(_ mount: borrowing Mount, _ context: inout Sleepable) throws(Errno) -> Use<Vnode> {
    do throws(Refusal) {
        return try mount.vnode(DevFs.rootNumber, .none, &context)
    } catch {
        if case .errno(let errno) = error { throw errno }
        throw .ENOMEM
    }
}
