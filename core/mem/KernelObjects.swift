// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation

// The kernel's memory objects (docs/lld/address-spaces.md, The parts). What they do is in
// Objects.swift and Collapse.swift.

#if hasFeature(Embedded)
/// What all memory objects share.
private struct Shared {
    let nodes: Zone
    /// The frame that reads of holes are given.
    let zeros: UInt32
}

private let shared = Late<Shared>()

/// Once, after `startEnder`, and before the first object is made.
public func startMemoryObjects() throws(Errno) {
    let nodes = try Zone(name: "page index", size: PageNode.bytes, alignment: PageNode.bytes)
    let zeros = try KernelWorld().takeFrame()
    KernelWorld().zero(zeros)
    try shared.start(Shared(nodes: nodes, zeros: zeros))
}

/// The nodes of the kernel's page indexes.
public struct KernelPageNodes: PageNodes {
    public init() {}
    public func take() -> UInt64 {
        // Sound: given back by `give`, once.
        guard let node = unsafe shared.value.nodes.allocate() else { return 0 }
        return UInt64(UInt(bitPattern: node))
    }
    public func give(_ node: UInt64) {
        // Sound: from `take`, and the index that had it forgets it.
        unsafe shared.value.nodes.free(UnsafeMutableRawPointer(bitPattern: UInt(node))!)
    }
}

/// The pages behind a program's memory. An entry or a shadow has a `Use` of it; a file's
/// node has a `Ref`.
public struct MemoryObject: ~Copyable, Used {
    public let references = RefCount()
    public let uses: UseCount
    let core: ObjectCore<KernelWorld>

    private init(_ kind: ObjectKind, pages: UInt64, uses: consuming UseCount) {
        self.uses = uses
        core = ObjectCore(KernelWorld(), kind, pages: pages)
    }

    deinit {
        // A file's pages, which stay while the file does. An anonymous object has none left.
        withInterruptsMasked { masked in core.freePages(KernelWorld(), &masked) }
    }

    /// A new object of this kind, with its first use. `ENOMEM`.
    public static func make(_ kind: ObjectKind, pages: UInt64) throws(Errno) -> Use<MemoryObject> {
        precondition(pages <= PageNode.pageLimit, "an object larger than every program")
        guard let object = Ref(MemoryObject(kind, pages: pages, uses: UseCount())) else { throw .ENOMEM }
        return Use(new: object)
    }

    /// A file's object with no use yet: its owner has a `Ref`, and each entry or shadow that
    /// will show it adds a use (docs/lld/vnode-layer.md, A file's memory). The owner takes
    /// its pages out, with `resize`, before it drops the last reference. `ENOMEM`.
    public static func makeFile(pages: UInt64) throws(Errno) -> Ref<MemoryObject> {
        precondition(pages <= PageNode.pageLimit, "an object larger than every program")
        guard let object = Ref(MemoryObject(.file, pages: pages, uses: UseCount(startingAt: 0))) else { throw .ENOMEM }
        return object
    }

    /// The object's state, under its lock.
    public borrowing func withLock<C: Context & ~Copyable, R>(
        _ context: inout C, _ body: (inout ObjectState<KernelWorld>, inout Spinning) -> R
    ) -> R {
        core.withLock(&context, body)
    }

    public static func giveBackLast(_ object: consuming Ref<MemoryObject>, _ context: inout Sleepable) {
        KernelWorld().end(lastUseOf: ObjectRef(UInt64(object.leak())), &context)
    }
}

extension KernelWorld {
    public func releaseOwner(_ owner: UInt64, _ context: inout Sleepable) {
        // Sound: `use(keeping:)` leaked it into the object's owner word, which is taken out
        // once. Dropping it drops what it holds.
        _ = unsafe Erased(adopting: UInt(owner))
    }
}

extension Ref where Object == MemoryObject {
    /// A use of a file's object, for a mapping. The object keeps `owner`, such as the use of
    /// its vnode, until it has no use left. Of several owners the first stays.
    public borrowing func use(keeping owner: consuming Erased, _ context: inout Sleepable) -> Use<MemoryObject> {
        var spare: Erased? = owner
        var use: Use<MemoryObject>? = nil
        object.withLock(&context) { state, spinning in
            use = Use(adding: self, &spinning)
            if state.owner == 0 { state.setOwner(UInt64(spare.take()!.leak())) }
        }
        _ = consume spare
        return use.take()!
    }
}

extension Use where Object == MemoryObject {
    /// The object, as the steps of `ObjectWorld` name it.
    public var ref: ObjectRef { ObjectRef(UInt64(objectAddress)) }
}

/// The bytes of a frame, through the direct map.
private func frameBytes(_ frame: UInt32) -> UnsafeMutableRawPointer {
    // Sound: every frame of RAM is in the direct map for good.
    unsafe UnsafeMutableRawPointer(bitPattern: UInt(frameTable.virtual(frameTable.address(frame))))!
}

/// Lends `body` the bytes of a frame that the caller reads, or has to itself.
public func withBytes<R>(ofFrame frame: UInt32, _ body: (inout MutableRawSpan) -> R) -> R {
    // Sound: a page of RAM, which the caller keeps until this returns.
    var bytes = unsafe MutableRawSpan(_unsafeStart: frameBytes(frame), byteCount: 4096)
    return body(&bytes)
}

/// `ObjectWorld.withPage` with the frame's bytes.
private func withPage<R>(
    of object: ObjectRef, _ page: UInt64, _ wanted: PageFault.Wanted, _ context: inout Sleepable,
    _ body: (inout MutableRawSpan) -> R
) throws(Errno) -> R {
    var written: UInt32? = nil
    let result = try KernelWorld().withPage(
        object, page, isWrite: wanted == .write, zeros: shared.value.zeros, &context
    ) { frame in
        if wanted == .write { written = frame }
        return withBytes(ofFrame: frame, body)
    }
    // A program may run what this object has in it. The frame may be another's by now,
    // which then only has its instructions made to agree once more.
    if let written { KernelWorld().wrote(written, &context) }
    return result
}

extension Use where Object == MemoryObject {
    /// Lends `body` the page's bytes, as `ObjectWorld.withPage` says. The page is made if it
    /// is missing and `wanted` is `.write`.
    public borrowing func withPage<R>(
        _ page: UInt64, _ wanted: PageFault.Wanted, _ context: inout Sleepable, _ body: (inout MutableRawSpan) -> R
    ) throws(Errno) -> R {
        try Core.withPage(of: ref, page, wanted, &context, body)
    }

    /// `ObjectWorld.resize`.
    public borrowing func resize(to pages: UInt64, _ context: inout Sleepable) {
        KernelWorld().resize(ref, to: pages, &context)
    }

    /// `ObjectWorld.takeOut`.
    public borrowing func takeOut(_ pages: Range<UInt64>, _ context: inout Sleepable) {
        KernelWorld().takeOut(ref, pages, &context)
    }
}

/// The same for who has a reference and no use: a file's node.
extension Ref where Object == MemoryObject {
    private var named: ObjectRef { ObjectRef(UInt64(address)) }

    public borrowing func withPage<R>(
        _ page: UInt64, _ wanted: PageFault.Wanted, _ context: inout Sleepable, _ body: (inout MutableRawSpan) -> R
    ) throws(Errno) -> R {
        try Core.withPage(of: named, page, wanted, &context, body)
    }

    public borrowing func resize(to pages: UInt64, _ context: inout Sleepable) {
        KernelWorld().resize(named, to: pages, &context)
    }
}

extension KernelWorld: ObjectWorld {
    public typealias Slots = PageIndex<KernelPageNodes>
    public typealias ObjectUse = Use<MemoryObject>

    private func pointer(_ object: ObjectRef) -> UnsafePointer<MemoryObject> {
        // Sound: an object's address, of which the caller has a use or a reference.
        unsafe UnsafePointer<MemoryObject>(bitPattern: UInt(object.rawValue))!
    }

    public subscript(object: ObjectRef) -> ObjectCore<KernelWorld> {
        // Sound: as in `pointer`.
        @_unsafeSelfDependentResult borrow { unsafe pointer(object).pointee.core }
    }

    public func makeSlots() -> Slots { PageIndex(KernelPageNodes()) }

    public func object(_ use: borrowing ObjectUse) -> ObjectRef { use.ref }
    public func share(_ use: borrowing ObjectUse) -> ObjectUse { use.share() }
    public func keep(_ use: consuming ObjectUse) -> UInt64 { UInt64(use.leak()) }
    public func takeBack(_ word: UInt64) -> ObjectUse {
        // Sound: a word that `keep` gave, and each is taken back once.
        unsafe Use(adopting: UInt(word))
    }
    public func endUnlessLast(_ use: consuming ObjectUse) -> ObjectRef? {
        guard let last = use.endUnlessLast() else { return nil }
        return ObjectRef(UInt64(last.leak()))
    }
    public func giveBackLastUse(_ object: ObjectRef, _ context: inout Spinning) -> Bool {
        // Sound: as in `pointer`.
        unsafe pointer(object).pointee.uses.giveBack(&context)
    }
    public func forget(_ object: ObjectRef) {
        // Sound: the reference that `endUnlessLast` or `giveBackLast` leaked. Dropped here.
        _ = unsafe Ref<MemoryObject>(adopting: UInt(object.rawValue))
    }
    public func hasOneUse(_ object: ObjectRef, _: inout Spinning) -> Bool {
        // Sound: as in `pointer`.
        unsafe pointer(object).pointee.uses.value == 1
    }
    public func makeObject(pages: UInt64) throws(Errno) -> ObjectUse {
        try MemoryObject.make(.anonymous, pages: pages)
    }

    public func takeFrame() throws(Errno) -> UInt32 {
        let first = try allocateFrames(order: 0, .page).leak()
        return frameTable.frame(first)
    }
    public func freeFrame(_ frame: UInt32) {
        // Sound: a single frame of use `page` that no object has. Dropped, so given back.
        _ = unsafe FrameBlock(adopting: frameTable.address(frame), order: 0)
    }
    public func zero(_ frame: UInt32) {
        // Sound: the caller has the frame, and nobody else writes it.
        unsafe frameBytes(frame).initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
    }
    public func copy(_ from: UInt32, to: UInt32) {
        // Sound: two frames: one that the caller reads, and one that it alone has.
        unsafe frameBytes(to).copyMemory(from: frameBytes(from), byteCount: 4096)
    }
    public func enter(_ frame: UInt32, _ object: ObjectRef, page: UInt64) {
        frameTable.enterObject(frame, object.rawValue, page: page)
    }
    public func move(_ frame: UInt32, to object: ObjectRef, page: UInt64) {
        frameTable.moveObject(frame, to: object.rawValue, page: page)
    }
    /// Under the list's lock: who clears a mapping holds the frame there.
    public func leave(_ frame: UInt32) -> Bool {
        withInterruptsMasked { masked in withMappingList(frame, &masked) { _ in frameTable.leaveObject(frame) } }
    }

    public func removeMappings(_ frame: UInt32, _ context: inout Sleepable) { removeAllMappings(frame, &context) }
}
#endif
