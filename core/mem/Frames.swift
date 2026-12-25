// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Synchronization

/// What a block of frames is used for. A page table's and a CPU area's are zeroed. `page` is
/// for programs and files, before a memory object has the frame and after.
public enum FrameUse: UInt8, Sendable { case pageTable, stack, cpuArea, mapping, slab, cached, page }

/// What a frame is, as its record says it.
public enum FrameState: Equatable, Sendable {
    /// No RAM is here.
    case absent
    /// RAM that is never given out.
    case reserved
    /// In the lists. `FrameWord.inside` for a frame that does not begin a free block.
    case free(order: UInt8)
    case kernel(FrameUse)
    case slab(head: Bool)
    /// A page of a memory object, or one that has left it and is still held.
    case object(holds: UInt32)
}

/// The state word of a record: the kind in the low byte, then what belongs to the kind.
struct FrameWord: Equatable, BitwiseCopyable {
    let rawValue: UInt64

    static var absent: FrameWord { FrameWord(rawValue: 0) }
    static var reserved: FrameWord { FrameWord(rawValue: 1) }
    /// The order of a free frame that does not begin a block: it is inside one, or on its
    /// way into the lists or out of them.
    static var inside: UInt8 { 0xff }
    static func free(_ order: UInt8) -> FrameWord { FrameWord(rawValue: 2 | UInt64(order) << 8) }
    /// `order` is that of the whole block, and `isHead` true for its first frame.
    static func kernel(_ use: FrameUse, order: UInt8, isHead: Bool) -> FrameWord {
        FrameWord(rawValue: 3 | UInt64(use.rawValue) << 8 | UInt64(order) << 16 | (isHead ? 1 << 24 : 0))
    }
    static func slab(zone: UInt32, order: UInt8, isHead: Bool) -> FrameWord {
        FrameWord(rawValue: 4 | UInt64(order) << 16 | (isHead ? 1 << 24 : 0) | UInt64(zone) << 32)
    }

    /// `isLeft`: no object has it any more, and the last hold frees it. `isFetchable`: every
    /// CPU's instruction cache agrees with it.
    static func object(holds: UInt32, isLeft: Bool, isFetchable: Bool) -> FrameWord {
        FrameWord(rawValue: 5 | (isLeft ? 1 << 24 : 0) | (isFetchable ? 1 << 25 : 0) | UInt64(holds) << 32)
    }

    var state: FrameState {
        switch rawValue & 0xff {
        case 1: .reserved
        case 2: .free(order: UInt8(truncatingIfNeeded: rawValue >> 8))
        case 3: .kernel(FrameUse(rawValue: UInt8(truncatingIfNeeded: rawValue >> 8)) ?? .cached)
        case 4: .slab(head: isHead)
        case 5: .object(holds: holds)
        default: .absent
        }
    }
    var isHead: Bool { rawValue & 1 << 24 != 0 }
    var order: UInt8 { UInt8(truncatingIfNeeded: rawValue >> 16) }
    var zone: UInt32 { UInt32(truncatingIfNeeded: rawValue >> 32) }
    var holds: UInt32 { UInt32(truncatingIfNeeded: rawValue >> 32) }
    var isLeft: Bool { rawValue & 1 << 24 != 0 }
    var isFetchable: Bool { rawValue & 1 << 25 != 0 }
}

extension Message.Line {
    public mutating func appendInterpolation(_ state: FrameState) {
        switch state {
        case .absent: appendLiteral("absent")
        case .reserved: appendLiteral("reserved")
        case .free(let order):
            appendLiteral("free, order ")
            appendInterpolation(order)
        case .kernel(let use):
            appendLiteral("kernel, use ")
            appendInterpolation(use.rawValue)
        case .slab(let head): appendLiteral(head ? "a slab's head" : "in a slab")
        case .object(let holds):
            appendLiteral("a memory object's, holds ")
            appendInterpolation(holds)
        }
    }
}

/// 48 bytes for each frame (docs/lld/kernel-memory.md, Frames).
struct FrameRecord: ~Copyable {
    let state: Atomic<UInt64>
    /// Frame numbers: the links of a free list, or of a zone's list of slabs.
    var next: UInt32, previous: UInt32
    /// For a slab's head: its first free item and how many are in use. For its other
    /// frames: the head. For a memory object's page: the object's address.
    var owner: UInt64
    /// For a memory object's page: its number there.
    var page: UInt64
    /// For the same: the first and the last mapping record, or 0. `mappingLists` guards them.
    var firstMapping: UInt64, lastMapping: UInt64
}

/// The records of all frames, and the only code that touches them. A frame is named by its
/// number, counted from `base`. Records exist for each 16 MiB block that has any RAM.
@safe public struct FrameTable: BuddyStore, BitwiseCopyable, Sendable {
    public static var recordsPerBlock: UInt32 { 1 << 12 }
    public static var recordSize: UInt64 { 48 }

    /// The frames whose records begin in the page that is `offset` bytes after frame 0's
    /// record. The last of them may end in the next page, which is mapped if this one is:
    /// a block's records fill whole pages.
    static func frames(inPageAt offset: UInt64) -> Range<UInt32> {
        let first = (offset + recordSize - 1) / recordSize, after = (offset + 4096 + recordSize - 1) / recordSize
        return UInt32(truncatingIfNeeded: first)..<UInt32(truncatingIfNeeded: after)
    }

    private let records: UInt64
    /// The physical address of frame 0.
    public let base: Address<Physical>
    /// What to add to a physical address to get a pointer to it.
    private let offset: UInt64

    /// `records` is where the record of frame 0 is, or would be. The records of every block
    /// with RAM must be memory that nothing else uses, for as long as the table is, and
    /// `physical + offset` must show the RAM.
    @unsafe public init(records: UInt64, base: Address<Physical>, offset: UInt64) {
        precondition(MemoryLayout<FrameRecord>.stride == Int(Self.recordSize))
        self.records = records
        self.base = base
        self.offset = offset
    }

    public func address(_ frame: UInt32) -> Address<Physical> { Address(base.rawValue + UInt64(frame) * 4096) }
    public func frame(_ address: Address<Physical>) -> UInt32 { UInt32((address.rawValue - base.rawValue) / 4096) }
    public func virtual(_ address: Address<Physical>) -> UInt64 { address.rawValue &+ offset }
    public func physical(_ virtual: UInt64) -> Address<Physical> { Address(virtual &- offset) }

    private func record(_ frame: UInt32) -> UnsafeMutablePointer<FrameRecord> {
        // Sound: `init`'s caller promises a record for each frame of a block with RAM, and
        // only such frames are asked for.
        unsafe UnsafeMutablePointer<FrameRecord>(bitPattern: UInt(records &+ UInt64(frame) * Self.recordSize))!
    }

    func word(_ frame: UInt32) -> FrameWord {
        // Sound: as in `record`. Relaxed: whoever hands a frame on orders its record.
        FrameWord(rawValue: unsafe record(frame).pointee.state.load(ordering: .relaxed))
    }

    public func state(_ frame: UInt32) -> FrameState { word(frame).state }

    /// False, and nothing changed, when the frame's word is not `expected`.
    func tryTake(_ frame: UInt32, from expected: FrameWord, to word: FrameWord) -> Bool {
        // Sound: as in `record`.
        unsafe record(frame).pointee.state.compareExchange(
            expected: expected.rawValue, desired: word.rawValue, ordering: .relaxed
        ).exchanged
    }

    func take(_ frame: UInt32, from expected: FrameWord, to word: FrameWord) {
        if !tryTake(frame, from: expected, to: word) {
            panic("frame \(address(frame)) is \(state(frame)), expected \(expected.state)")
        }
    }

    /// Writes a record from nothing.
    private func set(_ frame: UInt32, _ word: FrameWord) {
        // Sound: as in `record`. Nobody else knows the frame yet.
        unsafe record(frame).pointee.state.store(word.rawValue, ordering: .relaxed)
        // Sound: the same.
        unsafe record(frame).pointee.next = .max
        // Sound: the same.
        unsafe record(frame).pointee.previous = .max
        // Sound: the same.
        unsafe record(frame).pointee.owner = 0
        // Sound: the same.
        unsafe record(frame).pointee.page = 0
        // Sound: the same.
        unsafe record(frame).pointee.firstMapping = 0
        // Sound: the same.
        unsafe record(frame).pointee.lastMapping = 0
    }

    /// Step 4: writes every record of each block that has RAM. Usable frames are free, but
    /// in no list yet.
    func fill(_ runs: borrowing MemoryRuns) {
        var filled: UInt32 = 0  // records below this are written
        for index in 0..<runs.count {
            let run = runs[index]
            let first = frame(run.start)
            let after = first + UInt32(run.pages)
            var next = max(filled, first & ~(Self.recordsPerBlock - 1))
            let end = (after + Self.recordsPerBlock - 1) & ~(Self.recordsPerBlock - 1)
            while next < end {
                set(next, .absent)
                next += 1
            }
            filled = max(filled, end)
            let word: FrameWord = run.isUsable ? .free(FrameWord.inside) : .reserved
            for frame in first..<after { set(frame, word) }
        }
    }

    /// A block that `take` of the lists gave, or one in a CPU's cache, gets its use.
    func claim(_ first: UInt32, order: UInt8, _ use: FrameUse, from: FrameWord = .free(FrameWord.inside)) {
        for part in 0..<UInt32(1) << UInt32(order) {
            take(first + part, from: from, to: .kernel(use, order: order, isHead: part == 0))
        }
    }

    /// The reverse: every frame of the block goes to `to`. Panics when `first` does not
    /// begin a block of this order that is in use.
    func release(_ first: UInt32, order: UInt8, to: FrameWord = .free(FrameWord.inside)) {
        let found = word(first)
        guard case .kernel(let use) = found.state, use != .cached, found.isHead, found.order == order else {
            panic("frame \(address(first)) given back with order \(order), and is \(found.state)")
        }
        for part in 0..<UInt32(1) << UInt32(order) {
            take(first + part, from: .kernel(use, order: order, isHead: part == 0), to: to)
        }
    }

    /// Frames of use `slab` become a zone's.
    func makeSlab(_ first: UInt32, order: UInt8, zone: UInt32) {
        for part in 0..<UInt32(1) << UInt32(order) {
            take(first + part, from: .kernel(.slab, order: order, isHead: part == 0),
                 to: .slab(zone: zone, order: order, isHead: part == 0))
            // Sound: as in `record`. The block is this caller's alone.
            unsafe record(first + part).pointee.owner = part == 0 ? 0 : UInt64(first)
        }
    }

    /// The reverse, before the block is given back.
    func endSlab(_ first: UInt32, order: UInt8, zone: UInt32) {
        for part in 0..<UInt32(1) << UInt32(order) {
            take(first + part, from: .slab(zone: zone, order: order, isHead: part == 0),
                 to: .kernel(.slab, order: order, isHead: part == 0))
        }
    }

    /// The zone and the head of the slab that holds this frame. Nil when none does.
    func slab(holding frame: UInt32) -> (zone: UInt32, head: UInt32)? {
        let word = word(frame)
        guard case .slab(let head) = word.state else { return nil }
        return (word.zone, head ? frame : UInt32(truncatingIfNeeded: owner(frame)))
    }

    func owner(_ frame: UInt32) -> UInt64 {
        // Sound: as in `record`. The zone's lock guards a head's word.
        unsafe record(frame).pointee.owner
    }
    func setOwner(_ frame: UInt32, _ to: UInt64) {
        // Sound: the same.
        unsafe record(frame).pointee.owner = to
    }

    // MARK: Pages of memory objects (docs/lld/address-spaces.md, The parts)
    //
    // From `enterObject` on, the lock of the frame's list of mappings guards the state word
    // and the ends of that list. The object's lock guards `owner` and `page`.

    /// A single frame of use `page` becomes page `page` of the object at `object`.
    func enterObject(_ frame: UInt32, _ object: UInt64, page: UInt64) {
        // Sound: as in `record`. The frame is this caller's alone.
        unsafe record(frame).pointee.owner = object
        // Sound: the same.
        unsafe record(frame).pointee.page = page
        take(frame, from: .kernel(.page, order: 0, isHead: true), to: .object(holds: 0, isLeft: false, isFetchable: false))
    }

    /// Collapse gives a page to the object in front. Both objects' locks are held.
    func moveObject(_ frame: UInt32, to object: UInt64, page: UInt64) {
        _ = objectWord(frame)
        // Sound: as in `record`. The locks guard it.
        unsafe record(frame).pointee.owner = object
        // Sound: the same.
        unsafe record(frame).pointee.page = page
    }

    func object(_ frame: UInt32) -> (address: UInt64, page: UInt64) {
        // Sound: as in `record`. The object's lock guards it.
        unsafe (record(frame).pointee.owner, record(frame).pointee.page)
    }

    /// The word of a frame that must be an object's, or be held after that.
    private func objectWord(_ frame: UInt32) -> FrameWord {
        let found = word(frame)
        guard case .object = found.state else { panic("frame \(address(frame)) is \(found.state), expected a memory object's") }
        return found
    }

    /// The object lets go of the frame, whose mappings are gone. True: it is of use `page`
    /// again, and the caller frees it. False: it is held, and the last hold does.
    func leaveObject(_ frame: UInt32) -> Bool {
        let found = objectWord(frame)
        let mappings = mappings(frame)
        if found.isLeft || mappings.first != 0 {
            panic("frame \(address(frame)) leaves its object \(found.isLeft ? "twice" : "while it is mapped")")
        }
        if found.holds == 0 {
            take(frame, from: found, to: .kernel(.page, order: 0, isHead: true))
            return true
        }
        take(frame, from: found, to: .object(holds: found.holds, isLeft: true, isFetchable: false))
        return false
    }

    /// The frame stays until `dropHold`, whatever becomes of its object.
    func hold(_ frame: UInt32) {
        let found = objectWord(frame)
        if found.isLeft { panic("frame \(address(frame)) is held after it has left its object") }
        precondition(found.holds < .max)
        take(frame, from: found, to: .object(holds: found.holds + 1, isLeft: false, isFetchable: found.isFetchable))
    }

    /// True: it was the last, and no object has the frame. It is of use `page` again, and the
    /// caller frees it.
    func dropHold(_ frame: UInt32) -> Bool {
        let found = objectWord(frame)
        if found.holds == 0 { panic("frame \(address(frame)) has no hold to drop") }
        if found.isLeft && found.holds == 1 {
            take(frame, from: found, to: .kernel(.page, order: 0, isHead: true))
            return true
        }
        take(frame, from: found, to: .object(holds: found.holds - 1, isLeft: found.isLeft, isFetchable: found.isFetchable))
        return false
    }

    func isFetchable(_ frame: UInt32) -> Bool { objectWord(frame).isFetchable }
    func setFetchable(_ frame: UInt32, _ to: Bool) {
        let found = objectWord(frame)
        take(frame, from: found, to: .object(holds: found.holds, isLeft: found.isLeft, isFetchable: to))
    }

    func mappings(_ frame: UInt32) -> (first: UInt64, last: UInt64) {
        // Sound: as in `record`. The list's lock guards it.
        unsafe (record(frame).pointee.firstMapping, record(frame).pointee.lastMapping)
    }
    func setMappings(_ frame: UInt32, first: UInt64, last: UInt64) {
        // Sound: the same.
        unsafe record(frame).pointee.firstMapping = first
        // Sound: the same.
        unsafe record(frame).pointee.lastMapping = last
    }

    // The links. Whoever has the list the frame is on has its lock.
    public func next(_ unit: UInt32) -> UInt32 {
        // Sound: as in `record`.
        unsafe record(unit).pointee.next
    }
    public func setNext(_ unit: UInt32, _ to: UInt32) {
        // Sound: as in `record`.
        unsafe record(unit).pointee.next = to
    }
    public func previous(_ unit: UInt32) -> UInt32 {
        // Sound: as in `record`.
        unsafe record(unit).pointee.previous
    }
    public func setPrevious(_ unit: UInt32, _ to: UInt32) {
        // Sound: as in `record`.
        unsafe record(unit).pointee.previous = to
    }

    public func freeOrder(_ unit: UInt32) -> UInt8? {
        guard case .free(let order) = state(unit), order != FrameWord.inside else { return nil }
        return order
    }

    /// Only the lists call it, for a frame that is free.
    public func setFreeOrder(_ unit: UInt32, _ order: UInt8?) {
        let found = word(unit)
        guard case .free = found.state else { panic("frame \(address(unit)) is in a free list, and is \(found.state)") }
        take(unit, from: found, to: .free(order ?? FrameWord.inside))
    }
}

/// The buddy lists of one NUMA domain, of which M1 has one. Whoever owns them guards them.
public struct FrameLists: ~Copyable {
    private var buddy: Buddy<FrameTable>
    /// All frames that can ever be handed out.
    public private(set) var total: UInt64 = 0
    public var free: UInt64 { buddy.freeUnits }
    public var table: FrameTable { buddy.store }

    public init(_ table: FrameTable) { buddy = Buddy(table, largestOrder: 12) }

    /// Steps 4 and 5: the records of `runs`, and then the usable ones into the lists. Once.
    public mutating func fill(_ runs: borrowing MemoryRuns) {
        table.fill(runs)
        for index in 0..<runs.count where runs[index].isUsable {
            buddy.give(from: table.frame(runs[index].start), count: UInt32(runs[index].pages))
            total += runs[index].pages
        }
    }

    /// A frame that `fill` found reserved is one that can be handed out.
    public mutating func giveReserved(_ frame: UInt32) {
        table.take(frame, from: .reserved, to: .free(FrameWord.inside))
        buddy.give(frame, 0)
        total += 1
    }

    /// The first frame of a block that the caller claims. Nil when there is none as large.
    public mutating func take(_ order: UInt8) -> UInt32? { buddy.take(order) }

    /// A block whose frames are all free and inside.
    public mutating func give(_ first: UInt32, order: UInt8) { buddy.give(first, order) }
}

/// The single frames that one CPU keeps. Guarded by masked interrupts.
public struct FrameCache {
    public static var capacity: Int { 64 }
    /// How many are moved at once.
    public static var batch: Int { 32 }
    private static var held: FrameWord { .kernel(.cached, order: 0, isHead: true) }

    public private(set) var count = 0
    private var frames = InlineArray<64, UInt32>(repeating: 0)

    public init() {}

    /// Takes up to a batch from the lists, whose lock the caller holds.
    public mutating func fill(from lists: inout FrameLists) {
        while count < Self.batch, let frame = lists.take(0) {
            lists.table.claim(frame, order: 0, .cached)
            frames[count] = frame
            count += 1
        }
    }

    /// Gives a batch back to the lists, whose lock the caller holds.
    public mutating func drain(into lists: inout FrameLists) {
        var moved = 0
        while moved < Self.batch, count > 0 {
            count -= 1
            lists.table.take(frames[count], from: Self.held, to: .free(FrameWord.inside))
            lists.give(frames[count], order: 0)
            moved += 1
        }
    }

    /// A frame for `use`. Nil when the cache is empty.
    public mutating func take(_ use: FrameUse, _ table: FrameTable) -> UInt32? {
        guard count > 0 else { return nil }
        count -= 1
        table.claim(frames[count], order: 0, use, from: Self.held)
        return frames[count]
    }

    /// A frame that is in use comes back. There must be room.
    public mutating func give(_ frame: UInt32, _ table: FrameTable) {
        table.release(frame, order: 0, to: Self.held)
        frames[count] = frame
        count += 1
    }
}

#if hasFeature(Embedded)
/// 4 KiB << `order` of physical memory, aligned to its size. Whoever has this value owns it.
/// `@frozen` lets `leak` drop it without its `deinit`.
@frozen public struct FrameBlock: ~Copyable {
    /// 16 MiB.
    public static var largestOrder: UInt8 { 12 }

    public let first: Address<Physical>
    public let order: UInt8

    /// Of a block that `leak` gave, and that nobody else will adopt.
    @unsafe @inline(__always) public init(adopting first: Address<Physical>, order: UInt8) {
        self.first = first
        self.order = order
    }

    deinit { releaseFrames(first, order: order) }

    /// The block now belongs to whoever writes the address down, as in a page table.
    public consuming func leak() -> Address<Physical> {
        let first = first
        discard self
        return first
    }
}

/// The lists, behind their lock. Made by `startFrames`.
private let lists = Late<SpinLock<FrameLists>>()
/// The same table as the lists', for what needs no lock.
private let tables = Late<FrameTable>()
/// Each CPU's cache, or 0. Written before the CPU starts.
nonisolated(unsafe) private var caches = InlineArray<256, UInt64>(repeating: 0)

private func withLists<R>(_ body: (inout FrameLists) -> R) -> R {
    withInterruptsMasked { masked in
        lists.value.withLock(&masked) { lists, _ in body(&lists) }
    }
}

/// Steps 4 and 5 of "From boot to zones".
func startFrames(_ table: FrameTable, _ runs: borrowing MemoryRuns) {
    var all = FrameLists(table)
    all.fill(runs)
    do throws(Errno) {
        try tables.start(table)
        try lists.start(SpinLock(all, rank: .frames))
    } catch {
        panic("frames: \(error)")
    }
}

/// Frames that `startFrames` was told are reserved, and that nothing needs after all.
public func giveReservedFrames(from first: Address<Physical>, count: Int) {
    let table = frameTable
    withLists { lists in
        for page in 0..<count { lists.giveReserved(table.frame(first) + UInt32(page)) }
    }
}

/// Puts a CPU's cache at `memory`, which stays.
@unsafe func startFrameCache(of cpu: Int, at memory: UnsafeMutablePointer<FrameCache>) {
    // Sound: the caller's memory, which only this CPU will use.
    unsafe memory.initialize(to: FrameCache())
    caches[cpu] = UInt64(UInt(bitPattern: memory))
}

private func cache(_ cpu: Int) -> UnsafeMutablePointer<FrameCache>? {
    // Sound: 0, or what `startFrameCache` was given.
    unsafe UnsafeMutablePointer<FrameCache>(bitPattern: UInt(caches[cpu]))
}

var frameTable: FrameTable { tables.value }

/// Frames in all: what there is, what the lists have, and what the CPUs' caches have. Exact
/// only while no CPU allocates.
public func frameCounts() -> (total: UInt64, free: UInt64, cached: UInt64) {
    var cached: UInt64 = 0
    for cpu in 0..<256 {
        // Sound: a cache that was started stays.
        if let cache = unsafe cache(cpu) { cached += UInt64(unsafe cache.pointee.count) }
    }
    return withLists { (total: $0.total, free: $0.free, cached: cached) }
}

public func frameState(_ address: Address<Physical>) -> FrameState {
    let table = frameTable
    return table.state(table.frame(address))
}

/// Throws `ENOMEM`. Never waits. Any code may call it that holds no lock of rank `frames` or later.
public func allocateFrames(order: UInt8, _ use: FrameUse) throws(Errno) -> FrameBlock {
    guard lists.isStarted, order <= FrameBlock.largestOrder, use != .cached, !isAllocationRefused() else { throw .ENOMEM }
    let table = frameTable
    let first: UInt32? = withInterruptsMasked { masked in
        // Sound: a cache that was started stays, and is this CPU's while interrupts are masked.
        if order == 0, let cache = unsafe cache(Int(cpuId(&masked))) {
            // Sound: the same.
            if unsafe cache.pointee.count == 0 {
                // Sound: the same.
                lists.value.withLock(&masked) { lists, _ in unsafe cache.pointee.fill(from: &lists) }
            }
            // Sound: the same.
            return unsafe cache.pointee.take(use, table)
        }
        guard let first = lists.value.withLock(&masked, { lists, _ in lists.take(order) }) else { return nil }
        table.claim(first, order: order, use)
        return first
    }
    guard let first else { throw .ENOMEM }
    let address = table.address(first)
    if use == .pageTable || use == .cpuArea {
        // Sound: the block is this caller's, and `offset` shows RAM.
        unsafe UnsafeMutableRawPointer(bitPattern: UInt(table.virtual(address)))!
            .initializeMemory(as: UInt8.self, repeating: 0, count: 4096 << Int(order))
    }
    // Sound: just taken, and nobody else has it.
    return unsafe FrameBlock(adopting: address, order: order)
}

private func releaseFrames(_ first: Address<Physical>, order: UInt8) {
    let table = frameTable
    let frame = table.frame(first)
    withInterruptsMasked { masked in
        // Sound: as in `allocateFrames`.
        if order == 0, let cache = unsafe cache(Int(cpuId(&masked))) {
            // Sound: the same.
            if unsafe cache.pointee.count == FrameCache.capacity {
                // Sound: the same.
                lists.value.withLock(&masked) { lists, _ in unsafe cache.pointee.drain(into: &lists) }
            }
            // Sound: the same.
            unsafe cache.pointee.give(frame, table)
            return
        }
        table.release(frame, order: order)
        lists.value.withLock(&masked) { lists, _ in lists.give(frame, order: order) }
    }
}
#endif
