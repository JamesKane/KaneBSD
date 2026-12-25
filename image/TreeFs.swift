// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core
import KernelFoundation
import Security
import Synchronization
import Vfs

// A filesystem in memory for the tests of the walk and of changes. It is like UFS where that
// matters to the layer: directories with entries and link counts, `lastUse` that frees a file
// without a name and writes a changed one, numbers that are used again, a parent that is
// asked for by number, and answers that say to try again. It has only what the layer's public
// interface gives it.

var treeRootNumber: UInt64 { 1 }
var treeInodes: Int { 96 }
var treeEntries: Int { 256 }
var treeTextBytes: Int { 1024 }
/// A volume has room for the data of so many files, each of at most that.
var treeFiles: Int { 8 }
var treeFileBytes: Int { 256 * 1024 }
var treePageBytes: Int { 4096 }

/// Gives a reader a part of a page where it lies: a borrowed element of the table would be
/// copied to the stack first.
private func take(_ part: inout MutableRawSpan, into data: inout DataMover) -> Int {
    data.take(part.bytes)
}

/// What a test can make go wrong once, the next time it is asked.
enum TreeStep: UInt32 {
    case none = 0, node, lookup, find, create, remove, link, rename, readLink, lastUse, read, write, truncate
}

struct TreeInode: BitwiseCopyable {
    var isUsed = false
    var kind = VnodeKind.file
    var mode: UInt16 = 0
    var owner: UInt32 = 0
    var group: UInt32 = 0
    var links: UInt32 = 0
    /// Of a directory.
    var parent: UInt64 = 0
    var device: UInt64 = 0
    var textCount = 0
    /// Of a regular file. `data` is its room, counted from 1: 0 while it has none. Bytes of
    /// the room beyond `size` are zero.
    var size: UInt64 = 0
    var data = 0
}

struct TreeEntry: BitwiseCopyable {
    /// 0: a free entry.
    var directory: UInt64 = 0
    var id: UInt64 = 0
    var kind = VnodeKind.file
    var count = 0
    var name = InlineArray<255, UInt8>(repeating: 0)

    func isNamed(_ wanted: borrowing Name) -> Bool {
        if count != wanted.count { return false }
        for index in 0..<count where name[index] != wanted[index] { return false }
        return true
    }
}

struct TreeDisk: ~Copyable {
    var inodes: Table<TreeInode>
    var entries: Table<TreeEntry>
    var texts: Table<InlineArray<1024, UInt8>>
    var pages: Table<InlineArray<4096, UInt8>>
    /// Whose each room is, by inode number. 0: nobody's.
    var owners = InlineArray<8, UInt64>(repeating: 0)

    init() throws(Errno) {
        // Every try comes before the first of this is set.
        var inodes: Table<TreeInode> = try Table(capacity: treeInodes)
        for _ in 0..<treeInodes { try inodes.append(TreeInode()) }
        var entries: Table<TreeEntry> = try Table(capacity: treeEntries)
        for _ in 0..<treeEntries { try entries.append(TreeEntry()) }
        var texts: Table<InlineArray<1024, UInt8>> = try Table(capacity: treeInodes)
        for _ in 0..<treeInodes { try texts.append(InlineArray(repeating: 0)) }
        var pages: Table<InlineArray<4096, UInt8>> = try Table(capacity: treeFiles * treeFileBytes / treePageBytes)
        for _ in 0..<pages.capacity { try Self.addPage(&pages) }
        self.pages = pages
        inodes[Int(treeRootNumber)] = TreeInode(isUsed: true, kind: .directory, mode: 0o755, links: 2,
                                                parent: treeRootNumber)
        self.inodes = inodes
        self.entries = entries
        self.texts = texts
    }

    /// A page is large for a kernel stack, so no caller's frame has one.
    @inline(never) private static func addPage(_ pages: inout Table<InlineArray<4096, UInt8>>) throws(Errno) {
        try pages.append(InlineArray(repeating: 0))
    }

    /// Gives the file room, if it has none and there is some.
    mutating func makeRoom(_ id: Int) -> Bool {
        if inodes[id].data != 0 { return true }
        for index in 0..<treeFiles where owners[index] == 0 {
            owners[index] = UInt64(id)
            inodes[id].data = index + 1
            return true
        }
        return false
    }

    /// The page of the file that has the byte at `at`.
    borrowing func page(_ id: Int, _ at: Int) -> Int {
        (inodes[id].data - 1) * (treeFileBytes / treePageBytes) + at / treePageBytes
    }

    /// Zeroes of the page of `from` what lies before `end`, and returns where to go on.
    mutating func clear(_ id: Int, _ from: Int, to end: Int) -> Int {
        let page = page(id, from), offset = from % treePageBytes
        let count = min(treePageBytes - offset, end - from)
        for index in offset..<offset + count { pages[page][index] = 0 }
        return from + count
    }

    borrowing func entry(_ directory: UInt64, _ name: borrowing Name) -> Int? {
        for index in 0..<treeEntries where entries[index].directory == directory {
            if entries[index].isNamed(name) { return index }
        }
        return nil
    }
    borrowing func freeEntry() -> Int? {
        for index in 0..<treeEntries where entries[index].directory == 0 { return index }
        return nil
    }
    /// The lowest free number, so that numbers are used again soon.
    borrowing func freeInode() -> UInt64? {
        for index in 2..<treeInodes where !inodes[index].isUsed { return UInt64(index) }
        return nil
    }
    borrowing func isEmpty(_ directory: UInt64) -> Bool {
        for index in 0..<treeEntries where entries[index].directory == directory { return false }
        return true
    }
    mutating func enter(_ at: Int, _ directory: UInt64, _ name: borrowing Name, _ id: UInt64, _ kind: VnodeKind) {
        var entry = TreeEntry(directory: directory, id: id, kind: kind, count: name.count)
        for index in 0..<name.count { entry.name[index] = name[index] }
        entries[at] = entry
    }
}

/// What the tests read of it.
struct TreeCounts: ~Copyable {
    let nodes = Atomic<Int>(0)
    let endedNodes = Atomic<Int>(0)
    let volumes = Atomic<Int>(0)
    let endedVolumes = Atomic<Int>(0)
    let retries = Atomic<Int>(0)
    let lastUses = Atomic<Int>(0)
    let freed = Atomic<Int>(0)
    let settles = Atomic<Int>(0)
    /// The most of a thread's stack that was in use when a rename came here, under load.
    let deepest = Atomic<Int>(0)
    /// What the filesystem found wrong with the layer.
    let failures = Atomic<Int>(0)
}
let treeCounts = TreeCounts()

private func add(_ counter: borrowing Atomic<Int>) { counter.wrappingAdd(1, ordering: .relaxed) }
private func expect(_ isRight: Bool, _ what: StaticString) {
    if !isRight {
        add(treeCounts.failures)
        log("    walkfs: \(what)")
    }
}

enum TreeFs: FileSystem {
    struct Volume: ~Copyable {
        let disk: SpinLock<TreeDisk>
        /// No other volume has it: work that this one asks for must come back to it.
        let number: UInt64
        let draws = Atomic<UInt64>(1)
        /// Retries and pauses at random.
        let isRough = Atomic<Bool>(false)
        /// The step that goes wrong once, and how: 0 says to try again.
        private let wrongStep = Atomic<UInt32>(0)
        private let wrongErrno = Atomic<UInt32>(0)

        init() throws(Errno) {
            disk = SpinLock(try TreeDisk())
            number = UInt64(treeCounts.volumes.wrappingAdd(1, ordering: .relaxed).newValue)
        }
        deinit { add(treeCounts.endedVolumes) }

        func failNext(_ step: TreeStep, _ errno: Errno?) {
            wrongErrno.store(UInt32(truncatingIfNeeded: errno?.rawValue ?? 0), ordering: .relaxed)
            wrongStep.store(step.rawValue, ordering: .relaxed)
        }

        func draw() -> UInt64 {
            var random = draws.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
            random ^= random >> 31
            return (random &* 0xbf58_476d_1ce4_e5b9) >> 24
        }

        /// Before anything is changed: what the step is to answer instead.
        func ask(_ step: TreeStep, _ id: UInt64, _ context: inout Sleepable) throws(Refusal) {
            if wrongStep.compareExchange(expected: step.rawValue, desired: 0, ordering: .relaxed).exchanged {
                let errno = wrongErrno.load(ordering: .relaxed)
                if errno == 0 { throw .lookAgain(first: .work(kind: step.rawValue, id, number, 0, 0)) }
                throw .errno(Errno(rawValue: numericCast(errno))!)
            }
            if !isRough.load(ordering: .relaxed) { return }
            let random = draw()
            if random & 31 == 0 { throw .lookAgain(first: .work(kind: step.rawValue, id, number, 0, 0)) }
            if random & 127 == 1 { throw .lookAgain(first: .memory) }
            if random & 15 == 2 { sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context) }
        }
    }

    struct Node: ~Copyable {
        let id: UInt64
        var mode: UInt16
        var owner: UInt32
        var group: UInt32
        var links: UInt32
        let device: UInt64
        /// Something that `lastUse` writes.
        var isDirty = false
        var isFreed = false

        init(_ id: UInt64, _ inode: TreeInode) {
            self.id = id
            mode = inode.mode
            owner = inode.owner
            group = inode.group
            links = inode.links
            device = inode.device
            add(treeCounts.nodes)
        }
        deinit { add(treeCounts.endedNodes) }
    }
    typealias Content = Node

    static var name: StaticString { "walkfs" }

    // MARK: Life

    static func node(_ mount: borrowing Mount, _ volume: borrowing Volume, _ id: UInt64, _ context: inout Sleepable)
        throws(Refusal) -> NewVnode<Node> {
        try volume.ask(.node, id, &context)
        let inode = volume.disk.withLock(&context) { disk, _ in disk.inodes[Int(id)] }
        if !inode.isUsed { throw .errno(.ENOENT) }
        return NewVnode(inode.kind, Node(id, inode))
    }

    static func needsLastUse(_ file: borrowing Locked<Self>) -> Bool {
        file.node.isDirty || (file.node.links == 0 && !file.node.isFreed)
    }

    static func lastUse(_ file: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) -> Fate {
        add(treeCounts.lastUses)
        try file.volume.ask(.lastUse, file.node.id, &context)
        let isGone = file.node.links == 0
        writeBack(&file, &context)
        return isGone ? .reclaim : .keep
    }

    static func reclaim(_ file: inout Locked<Self>, _ context: inout Sleepable) { writeBack(&file, &context) }

    /// A changed file is written, and one without a name is freed, once: its number may be
    /// another file's afterwards.
    static func writeBack(_ file: inout Locked<Self>, _ context: inout Sleepable) {
        if file.node.isFreed { return }
        let id = file.node.id, mode = file.node.mode, owner = file.node.owner, group = file.node.group
        let links = file.node.links
        if links == 0 {
            var from = 0
            var end = 1
            while from < end {
                file.volume.disk.withLock(&context) { disk, _ in
                    end = Int(disk.inodes[Int(id)].size)
                    if from < end && disk.inodes[Int(id)].data != 0 { from = disk.clear(Int(id), from, to: end) }
                    else { from = end }
                }
            }
        }
        file.volume.disk.withLock(&context) { disk, _ in
            expect(disk.inodes[Int(id)].isUsed, "a file that is not on the disk is written")
            if links == 0 {
                let room = disk.inodes[Int(id)].data
                if room != 0 { disk.owners[room - 1] = 0 }
                disk.inodes[Int(id)] = TreeInode()
            } else {
                disk.inodes[Int(id)].mode = mode
                disk.inodes[Int(id)].owner = owner
                disk.inodes[Int(id)].group = group
                disk.inodes[Int(id)].links = links
            }
        }
        if links == 0 {
            file.node.isFreed = true
            add(treeCounts.freed)
        }
        file.node.isDirty = false
    }

    static func beforeRetry(_ mount: borrowing Mount, _ volume: borrowing Volume, _ work: Retry, _ context: inout Sleepable) {
        add(treeCounts.retries)
        if case .work(_, _, let number, _, _) = work {
            expect(number == volume.number, "the work of another mount")
        }
        // As one that writes out what is changed, without waiting.
        mount.forEachVnode(&context) { vnode, context in
            _ = vnode.object.tryExclusive(TreeFs.self, &context) { file, context in
                if file.node.isDirty && file.node.links != 0 { writeBack(&file, &context) }
            }
        }
    }

    static func synchroniseAll(_ mount: borrowing Mount, _ volume: borrowing Volume, _ context: inout Sleepable)
        throws(Refusal) {
        mount.forEachVnode(&context) { vnode, context in
            _ = vnode.object.withExclusive(TreeFs.self, &context) { file, context in
                if file.node.links != 0 { writeBack(&file, &context) }
            }
        }
    }

    // MARK: Shared

    static func root(_ volume: borrowing Volume) -> UInt64 { treeRootNumber }

    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _ context: inout Sleepable)
        throws(Refusal) -> UInt64 {
        expect(!name.isItself, "a lookup of .")
        try directory.volume.ask(.lookup, directory.node.id, &context)
        if directory.node.links == 0 { throw .errno(.ENOENT) }
        let id = directory.node.id
        let found: UInt64 = directory.volume.disk.withLock(&context) { disk, _ in
            if name.isParent { return disk.inodes[Int(id)].parent }
            guard let at = disk.entry(id, name) else { return 0 }
            return disk.entries[at].id
        }
        if found == 0 { throw .errno(.ENOENT) }
        return found
    }

    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes {
        FileAttributes(owner: file.node.owner, group: file.node.group, mode: file.node.mode,
                       isDirectory: file.vnode.kind == .directory)
    }

    static func status(_ file: borrowing Locked<Self>, _ context: inout Sleepable) throws(Refusal) -> FileStatus {
        var status = FileStatus(file.vnode.kind, mode: file.node.mode, links: UInt64(file.node.links),
                                owner: file.node.owner, group: file.node.group, id: file.node.id,
                                volume: file.vnode.mount.object.number, size: 0, blocks: 0, blockSize: 512)
        status.device = file.node.device
        let id = Int(file.node.id)
        status.size = file.volume.disk.withLock(&context) { disk, _ in disk.inodes[id].size }
        return status
    }

    static func readLink(_ link: borrowing Locked<Self>, _ into: inout MutableRawSpan, _ context: inout Sleepable)
        throws(Refusal) -> Int {
        if link.vnode.kind != .link { throw .errno(.EINVAL) }
        try link.volume.ask(.readLink, link.node.id, &context)
        let id = Int(link.node.id)
        let count = link.volume.disk.withLock(&context) { disk, _ in disk.inodes[id].textCount }
        let copied = min(count, into.byteCount)
        for index in 0..<copied {
            let byte = link.volume.disk.withLock(&context) { disk, _ in disk.texts[id][index] }
            into.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
        }
        return copied
    }

    static func readDirectory(_ directory: borrowing Locked<Self>, from cookie: UInt64, _ entries: inout DirectoryEntries,
                              _ context: inout Sleepable) throws(Refusal) -> Bool {
        var at = Int(cookie)
        while at < treeEntries {
            let entry = directory.volume.disk.withLock(&context) { disk, _ in disk.entries[at] }
            at += 1
            if entry.directory != directory.node.id { continue }
            let name = entry.name
            if !entries.add(name.span.bytes.extracting(0..<entry.count), id: entry.id, entry.kind, next: UInt64(at)) {
                return false
            }
        }
        return true
    }

    static func statistics(_ volume: borrowing Volume, _: inout Sleepable) throws(Refusal) -> VolumeStatistics {
        throw .errno(.EOPNOTSUPP)
    }
    static func read(_ file: borrowing Locked<Self>, at: UInt64, _ data: inout DataMover, _ context: inout Sleepable)
        throws(Refusal) {
        let id = Int(file.node.id)
        let size = file.volume.disk.withLock(&context) { disk, _ in disk.inodes[id].size }
        var from = at
        while from < size && data.remaining > 0 {
            // Also in the middle: the layer goes on where this stopped.
            try file.volume.ask(.read, file.node.id, &context)
            let want = Int(min(size - from, UInt64(treePageBytes)))
            let moved = file.volume.disk.withLock(&context) { disk, _ -> Int in
                let offset = Int(from) % treePageBytes
                let count = min(treePageBytes - offset, want)
                if disk.inodes[id].data == 0 { return data.takeZeros(count) }
                let page = disk.page(id, Int(from))
                // Lent as for a write: a borrowed element would be copied to the stack.
                var elements = disk.pages[page].mutableSpan
                var bytes = elements.mutableBytes
                var part = bytes._mutatingExtracting(offset..<offset + count)
                return take(&part, into: &data)
            }
            from += UInt64(moved)
        }
    }

    /// When rough it says to try again in the middle, or takes only a part, as a filesystem
    /// may.
    static func write(_ file: inout Locked<Self>, at: UInt64, _ data: inout DataMover, _ context: inout Sleepable)
        throws(Refusal) {
        let id = Int(file.node.id)
        var from = at
        while data.remaining > 0 {
            try file.volume.ask(.write, file.node.id, &context)
            if from >= UInt64(treeFileBytes) { throw .errno(.EFBIG) }
            let moved = file.volume.disk.withLock(&context) { disk, _ -> Int in
                if !disk.makeRoom(id) { return -1 }
                let offset = Int(from) % treePageBytes
                let page = disk.page(id, Int(from))
                var elements = disk.pages[page].mutableSpan
                var bytes = elements.mutableBytes
                var part = bytes._mutatingExtracting(offset..<offset + min(treePageBytes - offset, data.remaining))
                let count = data.give(&part)
                disk.inodes[id].size = max(disk.inodes[id].size, from + UInt64(count))
                return count
            }
            if moved < 0 { throw .errno(.ENOSPC) }
            from += UInt64(moved)
            if file.volume.isRough.load(ordering: .relaxed) && file.volume.draw() & 31 == 0 { return }
        }
    }

    static func truncate(_ file: inout Locked<Self>, to size: UInt64, _ context: inout Sleepable) throws(Refusal) {
        try file.volume.ask(.truncate, file.node.id, &context)
        if size > UInt64(treeFileBytes) { throw .errno(.EFBIG) }
        let id = Int(file.node.id)
        var from = Int(size)
        let old = file.volume.disk.withLock(&context) { disk, _ -> Int in
            let old = Int(disk.inodes[id].size)
            disk.inodes[id].size = size
            return old
        }
        while from < old {
            file.volume.disk.withLock(&context) { disk, _ in
                if disk.inodes[id].data != 0 { from = disk.clear(id, from, to: old) } else { from = old }
            }
        }
    }
    static func unmount(_ volume: borrowing Volume, _ context: inout Sleepable) {}

    // MARK: Exclusive

    static func find(_ directory: inout Locked<Self>, _ name: Name, for purpose: Purpose, _ context: inout Sleepable)
        throws(Refusal) -> Found {
        expect(!name.isItself && !name.isParent, "a find of a dot")
        try directory.volume.ask(.find, directory.node.id, &context)
        if directory.node.links == 0 { throw .errno(.ENOENT) }
        let id = directory.node.id
        var found: UInt64 = 0
        var at = -1
        directory.volume.disk.withLock(&context) { disk, _ in
            if let entry = disk.entry(id, name) {
                found = disk.entries[entry].id
                at = entry
            }
        }
        if at >= 0 { return .found(found, Place(UInt64(at))) }
        return .absent(Place(0))
    }

    /// A new inode with its name. `ENOSPC`.
    private static func enter(
        _ directory: borrowing Locked<Self>, _ name: borrowing Name, _ new: NewNode, _ text: RawSpan,
        _ context: inout Sleepable
    ) throws(Refusal) -> (inode: TreeInode, id: UInt64) {
        if text.byteCount > treeTextBytes { throw .errno(.ENAMETOOLONG) }
        let above = directory.node.id
        var inode = TreeInode(isUsed: true, kind: new.kind, mode: new.mode, owner: new.owner, group: new.group,
                              links: new.kind == .directory ? 2 : 1, parent: above, device: new.device)
        inode.textCount = text.byteCount
        var id: UInt64 = 0
        directory.volume.disk.withLock(&context) { disk, _ in
            expect(disk.entry(above, name) == nil, "a name is made twice")
            guard let free = disk.freeInode(), let at = disk.freeEntry() else { return }
            disk.inodes[Int(free)] = inode
            disk.enter(at, above, name, free, new.kind)
            id = free
        }
        if id == 0 { throw .errno(.ENOSPC) }
        for index in 0..<text.byteCount {
            let byte = text.load(fromByteOffset: index, as: UInt8.self)
            directory.volume.disk.withLock(&context) { disk, _ in disk.texts[Int(id)][index] = byte }
        }
        return (inode, id)
    }

    private static func make(
        _ directory: inout Locked<Self>, _ name: borrowing Name, _ new: NewNode, _ text: RawSpan,
        _ context: inout Sleepable
    ) throws(Refusal) -> Use<Vnode> {
        try directory.volume.ask(.create, directory.node.id, &context)
        let made = try enter(directory, name, new, text, &context)
        let use: Use<Vnode>
        do throws(Refusal) {
            use = try directory.vnode.mount.object.make(
                TreeFs.self, made.id, NewVnode(new.kind, Node(made.id, made.inode)), &context
            ) { file, context in file.node.isDirty = true }
        } catch {
            // As if nothing had been.
            let above = directory.node.id
            directory.volume.disk.withLock(&context) { disk, _ in
                if let at = disk.entry(above, name) { disk.entries[at] = TreeEntry() }
                disk.inodes[Int(made.id)] = TreeInode()
            }
            throw error
        }
        if new.kind == .directory {
            directory.node.links += 1
            directory.node.isDirty = true
        }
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

    static func link(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ file: inout Locked<Self>,
                     _ context: inout Sleepable) throws(Refusal) {
        expect(file.vnode.kind != .directory, "a link to a directory")
        try directory.volume.ask(.link, directory.node.id, &context)
        // A file without a name gets none again.
        if file.node.links == 0 { throw .errno(.ENOENT) }
        let above = directory.node.id, id = file.node.id, kind = file.vnode.kind
        var isEntered = false
        directory.volume.disk.withLock(&context) { disk, _ in
            expect(disk.entry(above, name) == nil, "a name is made twice")
            if let at = disk.freeEntry() {
                disk.enter(at, above, name, id, kind)
                isEntered = true
            }
        }
        if !isEntered { throw .errno(.ENOSPC) }
        file.node.links += 1
        file.node.isDirty = true
    }

    private static func clear(_ volume: borrowing Volume, _ at: Int, _ directory: UInt64, _ name: borrowing Name,
                              _ id: UInt64, _ context: inout Sleepable) {
        volume.disk.withLock(&context) { disk, _ in
            expect(disk.entries[at].directory == directory && disk.entries[at].id == id && disk.entries[at].isNamed(name),
                   "a place that does not hold the name")
            disk.entries[at] = TreeEntry()
        }
    }

    static func remove(_ directory: inout Locked<Self>, _ name: Name, at place: consuming Place,
                       _ file: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) {
        expect(file.vnode.kind != .directory, "a removal of a directory as a file")
        try directory.volume.ask(.remove, directory.node.id, &context)
        clear(directory.volume, Int(place.first), directory.node.id, name, file.node.id, &context)
        file.node.links -= 1
        file.node.isDirty = true
    }

    static func removeDirectory(_ parent: inout Locked<Self>, _ name: Name, at place: consuming Place,
                                _ directory: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) {
        expect(directory.vnode.kind == .directory, "rmdir of what is no directory")
        try parent.volume.ask(.remove, parent.node.id, &context)
        let id = directory.node.id
        if !parent.volume.disk.withLock(&context, { disk, _ in disk.isEmpty(id) }) { throw .errno(.ENOTEMPTY) }
        clear(parent.volume, Int(place.first), parent.node.id, name, id, &context)
        directory.node.links = 0
        directory.node.isDirty = true
        parent.node.links -= 1
        parent.node.isDirty = true
    }

    static func rename(_ nodes: inout RenameSet, _ from: Name, at source: consuming Place, _ to: Name,
                       at target: consuming Place, _ context: inout Sleepable) throws(Refusal) {
        let hasTarget = nodes.hasTarget
        let isRough = nodes.with(TreeFs.self, .fromDirectory) { $0.volume.isRough.load(ordering: .relaxed) }
        if isRough { _ = treeCounts.deepest.max(stackBytesInUse(), ordering: .relaxed) }
        let fromId = nodes.with(TreeFs.self, .fromDirectory) { $0.node.id }
        try nodes.with(TreeFs.self, .fromDirectory) { (directory) throws(Refusal) in
            try directory.volume.ask(.rename, fromId, &context)
        }
        let toId = nodes.with(TreeFs.self, .toDirectory) { $0.node.id }
        let id = nodes.with(TreeFs.self, .source) { $0.node.id }
        let isDirectory = nodes.with(TreeFs.self, .source) { $0.vnode.kind == .directory }
        let kind = nodes.with(TreeFs.self, .source) { $0.vnode.kind }
        var replaced: UInt64 = 0
        var isReplacedDirectory = false
        if hasTarget {
            replaced = nodes.with(TreeFs.self, .target) { $0.node.id }
            isReplacedDirectory = nodes.with(TreeFs.self, .target) { $0.vnode.kind == .directory }
            expect(replaced != id, "a rename over the same file")
            if isReplacedDirectory {
                let isEmpty = nodes.with(TreeFs.self, .target) { file in
                    file.volume.disk.withLock(&context) { disk, _ in disk.isEmpty(replaced) }
                }
                if !isEmpty { throw .errno(.ENOTEMPTY) }
            }
        }
        let entry = TreeEntry(directory: toId, id: id, kind: kind)
        if !move(&nodes, entry, to, Int(source.first), hasTarget ? Int(target.first) : -1, fromId, &context) {
            throw .errno(.ENOSPC)
        }
        relink(&nodes, hasTarget: hasTarget, isDirectory: isDirectory, isReplacedDirectory: isReplacedDirectory)
    }

    /// The entries: the source's name goes, and the target's comes. False when there is no
    /// room.
    @inline(never) private static func move(
        _ nodes: inout RenameSet, _ entry: TreeEntry, _ to: borrowing Name, _ sourceAt: Int, _ targetAt: Int,
        _ fromId: UInt64, _ context: inout Sleepable
    ) -> Bool {
        let isDirectory = entry.kind == .directory
        var isFull = false
        nodes.with(TreeFs.self, .source) { file in
            file.volume.disk.withLock(&context) { disk, _ in
                var at = targetAt
                if at < 0 {
                    guard let free = disk.freeEntry() else {
                        isFull = true
                        return
                    }
                    expect(disk.entry(entry.directory, to) == nil, "a target that was not told of")
                    at = free
                }
                disk.enter(at, entry.directory, to, entry.id, entry.kind)
                expect(disk.entries[sourceAt].id == entry.id && disk.entries[sourceAt].directory == fromId,
                       "a source that is not at its place")
                disk.entries[sourceAt] = TreeEntry()
                if isDirectory { disk.inodes[Int(entry.id)].parent = entry.directory }
            }
        }
        return !isFull
    }

    @inline(never) private static func relink(
        _ nodes: inout RenameSet, hasTarget: Bool, isDirectory: Bool, isReplacedDirectory: Bool
    ) {
        if hasTarget {
            nodes.with(TreeFs.self, .target) { file in
                file.node.links = isReplacedDirectory ? 0 : file.node.links - 1
                file.node.isDirty = true
            }
        }
        // A directory's `..` is a link of its parent.
        if isDirectory && !nodes.isOneDirectory {
            nodes.with(TreeFs.self, .fromDirectory) { directory in
                directory.node.links -= 1
                directory.node.isDirty = true
            }
            nodes.with(TreeFs.self, .toDirectory) { directory in
                directory.node.links += 1
                directory.node.isDirty = true
            }
        }
        if isReplacedDirectory {
            nodes.with(TreeFs.self, .toDirectory) { directory in
                directory.node.links -= 1
                directory.node.isDirty = true
            }
        }
    }

    static func settle(_ directory: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) {
        add(treeCounts.settles)
    }
}
