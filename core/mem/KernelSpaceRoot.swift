// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import KernelFoundation
import Maps

// The kernel's address spaces (docs/lld/address-spaces.md, The parts). What they do is in
// SpaceRoot.swift and MappingLists.swift.

#if hasFeature(Embedded)
private var listLocks: Int { 256 }

/// What all spaces share.
private struct Shared: ~Copyable {
    let records: Zone
    /// The locks of the frames' lists of mappings, by frame number.
    let lists: InlineArray<256, SpinLock<Void>>
}

private let shared = Late<Shared>()

/// Once, after `startMemoryObjects`, and before the first space is made.
public func startAddressSpaces() throws(Errno) {
    let records = try Zone(name: "mappings", size: 32, alignment: 32)
    try shared.start(Shared(records: records, lists: InlineArray { _ in SpinLock((), rank: .mappingLists) }))
}

/// A program's tables: frames, reached through the direct map.
public struct KernelProgramMemory: ProgramTableMemory {
    public init() {}
    public func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot { KernelTables().slot(table, index) }
    public func takeTable() throws(Errno) -> Address<Physical> {
        let table = try allocateFrames(order: 0, .pageTable).leak()
        // The zeroed page is seen by every walker before its address is. QEMU does not check
        // this.
        fenceForTableWalkers()
        return table
    }
    public func giveTable(_ table: Address<Physical>) {
        // Sound: from `takeTable`, and no table or root names it any more.
        _ = unsafe FrameBlock(adopting: table, order: 0)
    }
    public func address(ofFrame frame: UInt32) -> Address<Physical> { frameTable.address(frame) }
    public func frame(at address: Address<Physical>) -> UInt32 { frameTable.frame(address) }
}

/// A space's root, and its page tables. It outlives the space while somebody removes
/// mappings. Whoever made it calls `end` before dropping the reference.
public struct SpaceRoot: ~Copyable, Counted {
    public let references = RefCount()
    let core: SpaceCore<KernelWorld>

    private init(_ table: consuming LayoutTables<KernelPageTable, KernelProgramMemory>) {
        core = SpaceCore(KernelWorld(), table)
    }

    deinit {
        // Ended already, or never used: a `deinit` cannot take the records of pages out in
        // time, since a record's owner holds no reference.
        withInterruptsMasked { masked in KernelWorld().endUnused(core, &masked) }
    }

    /// An empty space, with the kernel's half. `ENOMEM`.
    public static func make() throws(Errno) -> Ref<SpaceRoot> {
        let walker = KernelSpace.walker
        let table = try LayoutTables(walker.layout, KernelProgramMemory(), kernelRoot: walker.root)
        guard let space = Ref(SpaceRoot(table)) else { throw .ENOMEM }
        return space
    }
}

extension Ref where Object == SpaceRoot {
    private var space: SpaceRef { SpaceRef(UInt64(address)) }

    /// The address of the space's `UserRoot`, for `UserSide.root` and `switchSpace`. It stays
    /// as long as the reference.
    public var userRoot: UInt64 {
        // A type with an atomic in it is never copied or moved while it is borrowed, so this
        // is its place in the object.
        withUnsafePointer(to: object.core.user) { UInt64(UInt(bitPattern: $0)) }
    }

    /// `SpaceWorld.enter`.
    public borrowing func enter(
        _ page: UInt64, frame: UInt32, _ protection: Protection, type: MemoryType = .normal,
        replacing: Bool = false, _ context: inout Sleepable
    ) throws(Errno) -> Entered {
        try KernelWorld().enter(space, page: page, frame: frame, protection, type, replacing: replacing, &context)
    }

    /// `SpaceWorld.remove`.
    public borrowing func remove(_ page: UInt64, frame: UInt32, _ context: inout Sleepable) {
        KernelWorld().remove(space, page: page, frame: frame, &context)
    }

    /// `SpaceWorld.clear`.
    public borrowing func clear(_ pages: PageSpan, _ context: inout Sleepable) {
        KernelWorld().clear(space, pages, &context)
    }

    /// `SpaceWorld.restrict`.
    public borrowing func restrict(_ pages: PageSpan, to protection: Protection, _ context: inout Sleepable) {
        KernelWorld().restrict(space, pages, to: protection, &context)
    }

    /// `SpaceWorld.end`.
    public borrowing func end(_ context: inout Sleepable) {
        KernelWorld().end(space, &context)
    }

    /// `SpaceWorld.entry`.
    public borrowing func entry<C: Context & ~Copyable>(_ page: UInt64, _ context: inout C) -> SpaceEntry {
        KernelWorld().entry(space, page: page, &context)
    }
}

// What `MemoryWorld` asks of the kernel for a program's pages.
extension KernelWorld {
    @inline(__always) public func invalidateUserHere(_ start: UInt64, pages: Int) {
        if pages == 0 { Arch.invalidateUserHere() } else { Arch.invalidateUserHere(Address(start), pages: pages) }
    }
    @inline(__always) public func invalidateUserOthers(_ start: UInt64, pages: Int, _ cpus: CpuSet) {
        Arch.invalidateUserOthers(Address(start), pages: pages, cpus)
    }
    @inline(__always) public func hasUserRoot(_ root: UInt64) -> Bool { Arch.hasUserRoot(Address(root)) }
}

extension KernelWorld: SpaceWorld {
    public typealias Tables = LayoutTables<KernelPageTable, KernelProgramMemory>

    private func pointer(_ space: SpaceRef) -> UnsafePointer<SpaceRoot> {
        // Sound: a space's address, of which the caller has a reference, or whose record it
        // has found under the list's lock.
        unsafe UnsafePointer<SpaceRoot>(bitPattern: UInt(space.rawValue))!
    }

    public subscript(space space: SpaceRef) -> SpaceCore<KernelWorld> {
        // Sound: as in `pointer`.
        @_unsafeSelfDependentResult borrow { unsafe pointer(space).pointee.core }
    }

    public func refer(to space: SpaceRef) {
        // Sound: the owner's reference stands while a record names the space.
        let owners = unsafe Ref<SpaceRoot>(adopting: UInt(space.rawValue))
        let new = owners.share()
        _ = owners.leak()
        _ = new.leak()
    }
    public func release(_ space: SpaceRef) {
        // Sound: the reference that `refer` made. Dropped here.
        _ = unsafe Ref<SpaceRoot>(adopting: UInt(space.rawValue))
    }

    public func takeRecord() -> UInt64 {
        // Sound: given back by `giveRecord`, once.
        guard let record = unsafe shared.value.records.allocate() else { return 0 }
        return UInt64(UInt(bitPattern: record))
    }
    public func giveRecord(_ record: UInt64) {
        // Sound: from `takeRecord`, and no list has it.
        unsafe shared.value.records.free(UnsafeMutableRawPointer(bitPattern: UInt(record))!)
    }
    private func word(_ record: UInt64, _ word: Int) -> UnsafeMutablePointer<UInt64> {
        precondition(word >= 0 && word < 4)
        // Sound: a record is 32 bytes of the zone, and the word is one of its four.
        return unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(record) + 8 * UInt(word))!
    }
    public func load(record: UInt64, _ word: Int) -> UInt64 {
        // Sound: the list's lock guards a record that is in it.
        unsafe self.word(record, word).pointee
    }
    public func store(record: UInt64, _ word: Int, _ value: UInt64) {
        // Sound: the same.
        unsafe self.word(record, word).pointee = value
    }

    public func withMappingList<C: Context & ~Copyable, R>(
        _ frame: UInt32, _ context: inout C, _ body: (inout Spinning) -> R
    ) -> R {
        shared.value.lists[Int(frame) % listLocks].withLock(&context) { _, spinning in body(&spinning) }
    }
    public func mappings(_ frame: UInt32) -> (first: UInt64, last: UInt64) { frameTable.mappings(frame) }
    public func setMappings(_ frame: UInt32, first: UInt64, last: UInt64) {
        frameTable.setMappings(frame, first: first, last: last)
    }
    public func holds(_ frame: UInt32) -> UInt32 {
        guard case .object(let holds) = frameTable.state(frame) else {
            panic("frame \(frameTable.address(frame)) is \(frameTable.state(frame)), and has no holds to count")
        }
        return holds
    }
    public func addHold(_ frame: UInt32) { frameTable.hold(frame) }
    public func dropHold(_ frame: UInt32) -> Bool { frameTable.dropHold(frame) }
    public func freeHeldFrame(_ frame: UInt32) { freeFrame(frame) }

    public func prepareMapping(_ frame: UInt32, _ protection: Protection) {
        let isFetchable = frameTable.isFetchable(frame)
        if protection.contains(.execute) && !isFetchable { syncInstructionCache(frameTable.address(frame)) }
        // What a writable mapping lets in, no cache has been told of.
        frameTable.setFetchable(frame, !protection.contains(.write) && (isFetchable || protection.contains(.execute)))
    }

    public func loadUserRoot(_ root: Address<Physical>) { Arch.loadUserRoot(root) }
    public func loadKernelRoot() { Arch.loadKernelRoot(KernelSpace.walker.root) }
    public func invalidateHere(userPage page: UInt64) { Arch.invalidateHere(page: Address<UserVirtual>(page << 12)) }

    public func shootDown(_ first: UInt64, pages: UInt64, of space: SpaceRef, _ context: inout Sleepable) {
        Core.shootDown(first << 12, pages: Int(pages), of: self[space: space].user, &context)
    }
    public func shootDownAll(_ context: inout Sleepable) {
        // So many pages that every CPU forgets everything, whatever the addresses.
        Core.shootDown(PageRange(start: Address(0), pages: 1 << 20), &context)
    }
}
#endif
