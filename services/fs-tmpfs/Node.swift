// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Maps
import Vfs

// What a `tmpfs` is made of (stock: sys/fs/tmpfs, for what it does).
//
// A file is a `TmpNode`. It lives from its making until it has no name and no vnode, or the
// mount ends: a vnode that is thrown away and made again finds it in the volume's table by
// its number. A vnode's node is a reference to it. The vnode's lock keeps changes apart. The
// spin lock here is for who reads under the shared lock while another does the same and
// writes the access time, and for who may not wait: nothing is allocated or freed under it.

var pageBytes: UInt64 { 4096 }
func pageCount(_ bytes: UInt64) -> UInt64 { bytes / pageBytes + (bytes % pageBytes == 0 ? 0 : 1) }

/// What may change of a file.
struct Attributes: BitwiseCopyable {
    var mode: UInt16
    var user: UInt32
    var group: UInt32
    var flags: UInt32 = 0
    var links: UInt32
    /// Of a file's bytes and of a link's text.
    var size: UInt64 = 0
    /// A directory's parent. 0 once it is removed.
    var parent: UInt64 = 0
    /// How many pages of the file's object are there.
    var pages: UInt64 = 0
    var accessed: Timestamp
    var modified: Timestamp
    var changed: Timestamp
    var born: Timestamp

    init(mode: UInt16, user: UInt32, group: UInt32, links: UInt32) {
        self.mode = mode
        self.user = user
        self.group = group
        self.links = links
        let time = currentTime()
        (accessed, modified, changed, born) = (time, time, time, time)
    }

    mutating func touchChanged() { changed = currentTime() }
    mutating func touchModified() {
        let time = currentTime()
        (modified, changed) = (time, time)
    }

    var isImmutable: Bool { flags & FileFlags.immutable != 0 }
    var isAppendOnly: Bool { flags & FileFlags.append != 0 }
    var keepsItsName: Bool { flags & (FileFlags.immutable | FileFlags.append | FileFlags.noUnlink) != 0 }
}

/// Stock's `st_flags` (sys/stat.h), as far as `tmpfs` looks at them.
enum FileFlags {
    static var immutable: UInt32 { 0x0002_0002 }
    static var append: UInt32 { 0x0004_0004 }
    static var noUnlink: UInt32 { 0x0010_0010 }
    /// Those that stock's `tmpfs` takes.
    static var known: UInt32 { 0x0017_bf9f }
}

/// Time since boot: the kernel has no clock of the day yet.
func currentTime() -> Timestamp {
    let nanoseconds = now().nanoseconds
    return Timestamp(seconds: Int64(nanoseconds / 1_000_000_000), nanoseconds: UInt32(nanoseconds % 1_000_000_000))
}

struct NodeState: ~Copyable {
    var attributes: Attributes
    /// Empty for what is no directory.
    var directory = Directory()
}

struct TmpNode: Counted, ~Copyable {
    let references = RefCount()
    let id: UInt64
    let kind: VnodeKind
    /// Of a device's file.
    let device: UInt64
    /// A file's data. `read`, `write` and mappings use the same pages.
    let object: Ref<MemoryObject>?
    /// Of a symbolic link: as long as it is.
    let text: Table<UInt8>
    let state: SpinLock<NodeState>

    /// Lends the state. Anywhere, and without waiting.
    borrowing func withState<R: ~Copyable>(_ body: (inout NodeState) -> R) -> R {
        withInterruptsMasked { masked in state.withLock(&masked) { state, _ in body(&state) } }
    }

    var attributes: Attributes { withState { $0.attributes } }

    /// A change of the attributes.
    borrowing func change(_ body: (inout Attributes) -> Void) { withState { body(&$0.attributes) } }
}

/// A file in the volume's table, by its number.
struct Handle: MapEntry, ~Copyable {
    let node: Ref<TmpNode>
    mutating func split(after pages: UInt64) -> Handle { panic("tmpfs: a file of the table is split") }
    borrowing func continues(into next: borrowing Handle, after pages: UInt64) -> Bool { false }
}

struct Totals: ~Copyable {
    var files = EntryMap<Handle>(first: 0, end: .max)
    /// Files in the table, and those that are about to be.
    var nodes: UInt64 = 0
    /// Pages of data.
    var pages: UInt64 = 0
    /// Never used twice, as stock's.
    var nextId: UInt64 = TmpFs.rootNumber
    /// The most that a rename had of its stack, for the tests.
    var deepest = 0
}

/// What is kept of free memory for others: stock's `TMPFS_PAGES_MINRESERVED`, 4 MiB.
private var reservedPages: UInt64 { 1024 }

func isMemoryShort() -> Bool {
    let frames = frameCounts()
    return frames.free + frames.cached < reservedPages
}

/// What a file costs beside its data: itself and its name.
private var nodeBytes: UInt64 { UInt64(MemoryLayout<TmpNode>.stride + MemoryLayout<Dirent>.stride) }

/// What a new file needs to be told beside what `NewNode` says.
struct NewFile: BitwiseCopyable {
    var kind: VnodeKind
    var mode: UInt16
    var user: UInt32
    var group: UInt32
    var device: UInt64 = 0
    var parent: UInt64 = 0
}

extension TmpFs {
    struct Volume: ~Copyable {
        /// `.max`: none.
        let pagesMax: UInt64
        let nodesMax: UInt64
        let maxFileSize: UInt64
        let measuresStack: Bool
        let totals = SpinLock(Totals())

        // Without it, 6.4.4 asserts as it makes the type's metadata.
        deinit {}

        /// Without a file: `makeRoot` comes next.
        init(_ options: Options) {
            let size = options.size
            pagesMax = size == 0 || size > UInt64(Int64.max) - pageBytes ? .max : pageCount(size)
            // Stock's `tmpfs_nodes_max`: as many as the size has room for.
            var nodes = options.nodes
            if nodes <= 3 {
                let perPage = (pageBytes + nodeBytes - 1) / nodeBytes
                nodes = pagesMax < UInt64(Int32.max) / perPage ? pagesMax * perPage : UInt64(Int32.max)
            }
            nodesMax = min(nodes, UInt64(Int32.max))
            let most = options.maxFileSize == 0 ? UInt64(Int64.max) : options.maxFileSize
            maxFileSize = min(most, UInt64(Int64.max))
            measuresStack = options.measuresStack
        }

        /// The root directory, whose owner and mode the options say. `ENOSPC` when there is
        /// little memory left or the size has no room for it, as stock.
        borrowing func makeRoot(_ options: Options) throws(Errno) {
            let root = NewFile(kind: .directory, mode: options.mode ?? 0o755, user: options.user ?? 0,
                               group: options.group ?? 0, parent: TmpFs.rootNumber)
            do throws(Refusal) {
                _ = try newNode(root, RawSpan())
            } catch {
                if case .errno(let errno) = error { throw errno }
                throw .ENOMEM
            }
        }

        /// A file that has no name yet, in the table. `ENOSPC` at a limit and without memory,
        /// as stock's `tmpfs_alloc_node`, and then nothing has changed.
        borrowing func newNode(_ file: NewFile, _ text: RawSpan) throws(Refusal) -> Ref<TmpNode> {
            if isMemoryShort() { throw .errno(.ENOSPC) }
            let id: UInt64? = withTotals { totals in
                if totals.nodes >= nodesMax { return nil }
                if pagesMax != .max && pagesMax < 1 + used(totals) { return nil }
                totals.nodes += 1
                let id = totals.nextId
                totals.nextId += 1
                return id
            }
            guard let id else { throw .errno(.ENOSPC) }
            do throws(Errno) {
                let node = try makeNode(file, id, text)
                var spares = try SpareNodes<Handle>(1)
                let handle = Handle(node: node.share())
                var joined = JoinedEntries<Handle>()
                var put: Handle? = handle
                withTotals { totals in
                    if let put = put.take() {
                        totals.files.insert(put, at: PageSpan(first: id, count: 1), &spares, joined: &joined)
                    }
                }
                return node
            } catch {
                withTotals { $0.nodes -= 1 }
                throw .errno(.ENOSPC)
            }
        }

        @inline(never) private borrowing func makeNode(_ file: NewFile, _ id: UInt64, _ text: RawSpan) throws(Errno)
            -> Ref<TmpNode> {
            var bytes = try Table<UInt8>(capacity: text.byteCount)
            for index in 0..<text.byteCount { try bytes.append(text.load(fromByteOffset: index, as: UInt8.self)) }
            var object: Ref<MemoryObject>? = nil
            if file.kind == .file { object = try MemoryObject.makeFile(pages: 0) }
            var attributes = Attributes(mode: file.mode, user: file.user, group: file.group,
                                        links: file.kind == .directory ? 2 : 1)
            attributes.size = UInt64(text.byteCount)
            attributes.parent = file.parent
            guard let node = Ref(TmpNode(id: id, kind: file.kind, device: file.device, object: object, text: bytes,
                                         state: SpinLock(NodeState(attributes: attributes)))) else { throw .ENOMEM }
            return node
        }

        borrowing func withTotals<R: ~Copyable>(_ body: (inout Totals) -> R) -> R {
            withInterruptsMasked { masked in totals.withLock(&masked) { totals, _ in body(&totals) } }
        }

        borrowing func find(_ id: UInt64) -> Ref<TmpNode>? {
            withTotals { totals in totals.files.withEntry(at: id) { _, handle in handle.node.share() } }
        }

        /// Stock's `tmpfs_pages_used`: the data, and what the files cost beside it.
        borrowing func used(_ totals: borrowing Totals) -> UInt64 {
            pageCount(totals.nodes * nodeBytes) + totals.pages
        }

        /// One more page of data, if the size allows it and there is memory.
        borrowing func takePage() -> Bool {
            if isMemoryShort() { return false }
            return withTotals { totals in
                // Stock counts the data only here (`tmpfs_can_alloc_page`).
                if totals.pages >= pagesMax { return false }
                totals.pages += 1
                return true
            }
        }

        /// The most that a rename had of its stack, if the options asked for that.
        borrowing func deepestRename() -> Int { withTotals { $0.deepest } }

        borrowing func givePages(_ count: UInt64) { withTotals { $0.pages -= count } }

        /// The file is gone: its pages leave the object and all page tables, and it leaves the
        /// table. Its memory goes with the last reference.
        borrowing func destroy(_ id: UInt64, _ context: inout Sleepable) {
            var removed = RemovedEntries<Handle>()
            withTotals { totals in
                if totals.files.remove(at: id, into: &removed) { totals.nodes -= 1 }
            }
            guard let entry = removed.popFirst() else { return }
            let node = entry.entry.node.share()
            let pages = node.object.attributes.pages
            switch node.object.object {
            case .some(let object):
                object.object.withLock(&context) { state, _ in state.setDead() }
                object.resize(to: 0, &context)
            case .none: break
            }
            node.object.change { $0.pages = 0 }
            givePages(pages)
        }

        /// The number of the first file in the table. Nil when there is none.
        borrowing func firstFile() -> UInt64? {
            withTotals { totals in totals.files.withEntry(atOrAfter: 0) { span, _ in span.first } }
        }
    }
}
