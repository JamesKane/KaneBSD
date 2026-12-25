// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The kernel's half of the address space: the final table, and what is mapped in the
// dynamic region (docs/lld/kernel-memory.md, From boot to zones, and Mappings).

/// Pages that were kept for tables, and that no table needed. They are free frames.
public struct SpareTablePages: ~Copyable {
    public let first: Address<Physical>
    public let count: Int
}

// MARK: Table memory

private let addedTables = Atomic<UInt64>(0)

/// The frames that have become tables of the running kernel. They stay.
public func pageTableFrames() -> UInt64 { addedTables.load(ordering: .relaxed) }

/// The tables in use: reached through the direct map, new ones from the frames.
public struct KernelTables: TableMemory {
    public init() {}

    public func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot {
        // Sound: a table is a page of RAM, which the direct map has for good.
        unsafe TableSlot(at: UnsafeMutableRawPointer(bitPattern: UInt(directMapped(table).rawValue) + 8 * UInt(index))!)
    }

    public mutating func addTable<Layout: PageTableLayout>(at slot: TableSlot, _ layout: Layout) throws(Errno) {
        try withInterruptsMasked { (masked: inout Masked) throws(Errno) in
            try space.value.tables.withLock(&masked) { (_: inout Void, _: inout Spinning) throws(Errno) in
                if slot.entry != .none { return }
                let table = try allocateFrames(order: 0, .pageTable).leak()
                addedTables.wrappingAdd(1, ordering: .relaxed)
                // The zeroed page is seen by every walker before its address is. QEMU does
                // not check this.
                fenceForTableWalkers()
                slot.set(layout.table(table))
            }
        }
    }
}

/// Before the switch: tables from the pool in the image, which the boot table maps. And
/// amd64's two pages below 1 MiB, which the loader's tables map one to one: the start page,
/// and the start table's root.
private struct BootTables: TableMemory {
    /// What a linked address of the image is above its physical one.
    let offset: UInt64
    let lowPages: Address<Physical>?
    private(set) var used = 0

    var pool: UInt64 { table_pool_address() }

    func pointer(_ table: Address<Physical>) -> UnsafeMutableRawPointer {
        let isLow = if let lowPages { table.rawValue &- lowPages.rawValue < 8192 } else { false }
        let linked = isLow ? table.rawValue : table.rawValue &+ offset
        // Sound: a page of the pool, or one that the boot table maps one to one.
        return unsafe UnsafeMutableRawPointer(bitPattern: UInt(linked))!
    }

    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot {
        // Sound: an entry of that page.
        unsafe TableSlot(at: pointer(table) + 8 * index)
    }

    /// The loader has zeroed .bss, and each page is given once.
    mutating func newTable() -> Address<Physical> {
        if used == Int(TABLE_POOL_PAGES) { panic("more than \(used) page tables are needed to start") }
        used += 1
        return Address(pool &+ UInt64(used - 1) * 4096 &- offset)
    }

    mutating func addTable<Layout: PageTableLayout>(at slot: TableSlot, _ layout: Layout) throws(Errno) {
        slot.set(layout.table(newTable()))
    }
}

/// Between the switch and the frames: what is left of the pool, and then pages of the runs.
private struct LaterTables: TableMemory {
    private(set) var next: UInt64
    private(set) var left: Int

    init(next: UInt64, left: Int) {
        self.next = next
        self.left = left
    }

    /// Enough for what one small range may need: a table on each level below the root. The
    /// one or two pages that were left before are lost.
    mutating func refill(_ runs: inout MemoryRuns) {
        if left >= 3 { return }
        guard let more = runs.take(pages: 32) else { panic("no memory for page tables") }
        (next, left) = (more.rawValue, 32)
    }

    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot { KernelTables().slot(table, index) }

    mutating func addTable<Layout: PageTableLayout>(at slot: TableSlot, _ layout: Layout) throws(Errno) {
        guard left > 0 else { throw .ENOMEM }
        let table = Address<Physical>(next)
        next += 4096
        left -= 1
        for index in 0..<512 { self.slot(table, index).set(.none) }
        fenceForTableWalkers()
        slot.set(layout.table(table))
    }
}

// MARK: The addresses of the dynamic region

private struct SlotRecord: BitwiseCopyable {
    var next: UInt32
    var previous: UInt32
    var order: UInt8
}

private var noOrder: UInt8 { .max }

@safe private struct SlotRecords: BuddyStore {
    let records: UnsafeMutablePointer<SlotRecord>

    func freeOrder(_ unit: UInt32) -> UInt8? {
        // Sound: there is a record for each slot, as here and below.
        let order = unsafe records[Int(unit)].order
        return order == noOrder ? nil : order
    }
    func setFreeOrder(_ unit: UInt32, _ order: UInt8?) {
        // Sound: as in `freeOrder`.
        unsafe records[Int(unit)].order = order ?? noOrder
    }
    func next(_ unit: UInt32) -> UInt32 {
        // Sound: as in `freeOrder`.
        unsafe records[Int(unit)].next
    }
    func setNext(_ unit: UInt32, _ to: UInt32) {
        // Sound: as in `freeOrder`.
        unsafe records[Int(unit)].next = to
    }
    func previous(_ unit: UInt32) -> UInt32 {
        // Sound: as in `freeOrder`.
        unsafe records[Int(unit)].previous
    }
    func setPrevious(_ unit: UInt32, _ to: UInt32) {
        // Sound: as in `freeOrder`.
        unsafe records[Int(unit)].previous = to
    }
}

/// How much of the dynamic region is handed out, in slots of `StackSlot.size`. Slot 0 is the
/// early console's.
private var slotCount: Int { (4 << 30) / (32 << 10) }
private var largestOrder: UInt8 { 16 }
private var largestPages: Int { (1 << 30) / 4096 }

private func address(ofSlot slot: UInt32) -> UInt64 {
    AddressMap.kernel.dynamic.start + UInt64(slot) * StackSlot.size
}

private func slot(of address: UInt64) -> UInt32 {
    UInt32((address - AddressMap.kernel.dynamic.start) / StackSlot.size)
}

/// Of a mapping of `pages`, with the unmapped page after it.
private func order(forPages pages: Int) -> UInt8 {
    let slots = (UInt64(pages + 1) * 4096 + StackSlot.size - 1) / StackSlot.size
    return UInt8(64 - (slots - 1).leadingZeroBitCount)
}

private func takeSlots<C: Context & ~Copyable>(_ order: UInt8, _ context: inout C) throws(Errno) -> UInt32 {
    guard let slot = space.value.addresses.withLock(&context, { buddy, _ in buddy.take(order) }) else { throw .ENOMEM }
    return slot
}

private func giveSlots<C: Context & ~Copyable>(_ slot: UInt32, _ order: UInt8, _ context: inout C) {
    space.value.addresses.withLock(&context) { buddy, _ in buddy.give(slot, order) }
}

// MARK: The space

private struct Space: ~Copyable {
    let layout: KernelPageTable
    let root: Address<Physical>
    let startRoot: Address<Physical>
    let startPage: Address<Physical>
    let addresses: SpinLock<Buddy<SlotRecords>>
    /// Held to add a table page.
    let tables: SpinLock<Void>
}

private let space = Late<Space>()

public enum KernelSpace {
    /// The layout of the running CPU, and the final table's root.
    public static var walker: PageTableWalker<KernelPageTable> {
        PageTableWalker(space.value.layout, root: space.value.root)
    }
    /// The root of the start table. Where the kernel's half has a root of its own, this is
    /// that of the user half.
    public static var startRoot: Address<Physical> { space.value.startRoot }
    /// The page that a CPU starts on, in memory.
    public static var startPage: Address<Physical> { space.value.startPage }

    /// Builds the final table and the start table, and changes to the final one. Once, on
    /// CPU 0, before there is another, with interrupts masked. On riscv64 CPU 0's hardware id
    /// is set.
    ///
    /// All of `runs` is mapped, so it ends within the direct map's reach. Pages for good are
    /// taken from it. `startPages` are two pages of RAM below 1 MiB that nothing else uses:
    /// amd64 needs them.
    public static func start(_ runs: inout MemoryRuns, imagePhysical: Address<Physical>,
                             startPages: Address<Physical>?) -> SpareTablePages {
        precondition(!space.isStarted && runs.count > 0)
        let map = AddressMap.kernel
        let base = runs[0].start.roundedDown(to: 1 << 30)
        setDirectMapBase(base)
        // Frame numbers have 32 bits.
        precondition(runs[runs.count - 1].end - base.rawValue <= min(map.direct.size, 1 << 44))

        let layout = currentPageTableLayout()
        let image = KernelImage.current
        let offset = image.start &- imagePhysical.rawValue
        // The first tables are in the image, and are reached through the direct map later.
        if imagePhysical < base || image.end &- offset > runs[runs.count - 1].end {
            panic("the image at \(imagePhysical) is beyond the RAM that the kernel can use")
        }
        var tables = BootTables(offset: offset, lowPages: startPages)
        let walker = PageTableWalker(layout, root: tables.newTable())
        // Records of the dynamic region's slots, and what each CPU needs to shoot down.
        let recordPages = (MemoryLayout<SlotRecord>.stride * slotCount + 4095) / 4096
        guard let recordMemory = runs.take(pages: UInt64(recordPages)),
              let shootDownMemory = runs.take(pages: UInt64(shootDownStatePages)) else {
            panic("no run of RAM for \(recordPages + shootDownStatePages) pages")
        }
        do throws(Errno) {
            try mapImage(walker, image, offset, &tables)
            try mapDirect(walker, &runs, image, offset, startPages, &tables)
            if let registers = earlyConsoleRegisters {
                try walker.map(map.earlyConsole.rawValue, to: registers, length: 4096, Access(.readWrite), .device, &tables)
            }
            // Where the kernel's half is shared by copying entries of the root, they are all
            // made now, so that none ever changes.
            func reserve(_ region: AddressMap.Region) throws(Errno) {
                var entry = region.start
                while entry <= region.last {
                    let slot = tables.slot(walker.root, layout.index(of: entry, at: layout.topLevel))
                    if slot.entry == .none { try tables.addTable(at: slot, layout) }
                    entry += map.rootEntrySpan
                }
            }
            try reserve(map.dynamic)
            try reserve(map.frameRecords)
        } catch {
            panic("the final table: error \(error.rawValue)")
        }
        let (startRoot, startPage) = makeStartTable(walker, offset, startPages, &tables)
        withInterruptsMasked { _ in
            table_switch(walker.root.rawValue)
            consoleMoved(to: map.earlyConsole)
        }
        var later = LaterTables(next: tables.pool &+ UInt64(tables.used) * 4096 &- offset,
                                left: Int(TABLE_POOL_PAGES) - tables.used)
        do throws(Errno) {
            try mapFrameRecords(walker, &runs, &later)
        } catch {
            panic("the frame records: error \(error.rawValue)")
        }

        // Sound: pages that were taken for this, seen through the direct map, which is on.
        let records = unsafe UnsafeMutablePointer<SlotRecord>(bitPattern: UInt(directMapped(recordMemory).rawValue))!
        unsafe records.initialize(repeating: SlotRecord(next: 0, previous: 0, order: noOrder), count: slotCount)
        var buddy = Buddy(unsafe SlotRecords(records: records), largestOrder: largestOrder)
        buddy.give(from: 1, count: UInt32(slotCount - 1))
        do throws(Errno) {
            try space.start(Space(layout: layout, root: walker.root, startRoot: startRoot, startPage: startPage,
                                  addresses: SpinLock(buddy, rank: .kernelAddresses),
                                  tables: SpinLock((), rank: .kernelPageTables)))
        } catch {
            panic("no memory for the kernel's address space")
        }
        // Sound: as above.
        unsafe startShootDown(in: UnsafeMutableRawPointer(bitPattern: UInt(directMapped(shootDownMemory).rawValue))!)
        withInterruptsMasked { masked in joinShootDowns(&masked) }
        return SpareTablePages(first: Address(later.next), count: later.left)
    }

    /// In pages of 4 KiB, with its three protections, and without the guards of the boot's
    /// stacks, which are in its .bss.
    private static func mapImage(_ walker: PageTableWalker<KernelPageTable>, _ image: KernelImage, _ offset: UInt64,
                                 _ tables: inout BootTables) throws(Errno) {
        func map(_ from: UInt64, _ to: UInt64, _ protection: Access.Protection) throws(Errno) {
            try walker.map(from, to: Address(from &- offset), length: to &- from, Access(protection), .normal,
                           largest: 0, &tables)
        }
        try map(image.start, image.textStart, .read)
        try map(image.textStart, image.dataStart, .readExecute)
        try map(image.dataStart, image.end, .readWrite)
        let unmapper = tables
        forEachBootGuard { guardStart in walker.unmap(guardStart, length: StackSlot.stackSize, in: unmapper) }
    }

    /// All RAM, with the largest pages that fit, but 4 KiB pages where it aliases code and
    /// data of the image: what may not be written by one address may not by the other.
    private static func mapDirect(_ walker: PageTableWalker<KernelPageTable>, _ runs: inout MemoryRuns,
                                  _ image: KernelImage, _ offset: UInt64, _ startPages: Address<Physical>?,
                                  _ tables: inout BootTables) throws(Errno) {
        let text = image.start &- offset, data = image.dataStart &- offset, end = image.end &- offset
        let startCode = startPages?.rawValue ?? 0
        // Sorted by address: the start page is below 1 MiB, where no image is.
        var aliases = InlineArray<3, (from: UInt64, to: UInt64, protection: Access.Protection)>(
            repeating: (0, 0, .read))
        aliases[0] = (startCode, startPages == nil ? startCode : startCode + 4096, .read)
        aliases[1] = (text, data, .read)
        aliases[2] = (data, end, .readWrite)
        let shift = AddressMap.kernel.direct.start &- directMapBase.rawValue

        var index = 0
        while index < runs.count {
            let first = runs[index]
            var from = first.start.rawValue
            var to = first.end
            index += 1
            // Runs that follow one another are one, whether they are usable or not.
            while index < runs.count {
                let next = runs[index]
                if next.start.rawValue != to { break }
                to = next.end
                index += 1
            }
            for number in 0..<3 {
                let alias = aliases[number]
                let low = max(alias.from, from), high = min(alias.to, to)
                if low >= high { continue }
                try walker.map(from &+ shift, to: Address(from), length: low - from, Access(.readWrite), .normal, &tables)
                try walker.map(low &+ shift, to: Address(low), length: high - low, Access(alias.protection), .normal,
                               largest: 0, &tables)
                from = high
            }
            try walker.map(from &+ shift, to: Address(from), length: to - from, Access(.readWrite), .normal, &tables)
        }
    }

    /// For each 16 MiB with any RAM, memory for the records of its 4096 frames. After the
    /// switch, since a large machine needs more tables for it than the pool has.
    private static func mapFrameRecords(_ walker: PageTableWalker<KernelPageTable>, _ runs: inout MemoryRuns,
                                        _ tables: inout LaterTables) throws(Errno) {
        let block: UInt64 = 16 << 20
        let perBlock = 4096 * FrameTable.recordSize
        var next: UInt64 = 0
        while true {
            // Taking pages changes the runs' number, but not what is RAM.
            var index = 0
            while index < runs.count && runs[index].end <= next { index += 1 }
            if index == runs.count { return }
            let at = max(next, runs[index].start.rawValue) & ~(block - 1)
            guard let records = runs.take(pages: perBlock / 4096) else { panic("no memory for the frame records") }
            let start = AddressMap.kernel.frameRecords.start + FrameTable.recordSize * ((at - directMapBase.rawValue) / 4096)
            tables.refill(&runs)
            try walker.map(start, to: records, length: perBlock, Access(.readWrite), .normal, largest: 0, &tables)
            publish(PageRange(start: Address(start), pages: Int(perBlock / 4096)))
            next = at + block
        }
    }

    /// Its kernel half is the final table's, and its user half maps the start page, one to one.
    private static func makeStartTable(
        _ final: PageTableWalker<KernelPageTable>, _ offset: UInt64, _ startPages: Address<Physical>?,
        _ tables: inout BootTables
    ) -> (root: Address<Physical>, page: Address<Physical>) {
        let places = startTablePlaces(imageOffset: offset, lowPages: startPages)
        let root = places.root ?? tables.newTable()
        let layout = final.layout
        for index in 0..<512 { tables.slot(root, index).set(.none) }
        if startTableSharesKernelRoot {
            for index in 256..<512 { tables.slot(root, index).set(tables.slot(final.root, index).entry) }
        }
        do throws(Errno) {
            try PageTableWalker(layout, root: root).map(
                places.page.rawValue, to: places.page, length: 4096, Access(.readExecute, isGlobal: false), .normal,
                largest: 0, &tables)
            // Sound: the start table is complete, and the page can still be written: the boot
            // table is in use.
            try unsafe useStartTable(root: root, kernelRoot: final.root, page: places.page,
                                     writable: tables.pointer(places.page))
        } catch {
            panic("the start table: error \(error.rawValue)")
        }
        return (root, places.page)
    }
}

/// Whether all of a range is RAM that the direct map shows.
func directMapHolds(_ range: PhysicalRange) -> Bool {
    let walker = KernelSpace.walker
    let base = directMapBase.rawValue
    var at = range.base.rawValue & ~4095
    while at < range.base.rawValue + range.size {
        guard at >= base, at - base < AddressMap.kernel.direct.size,
              walker.lookUp(AddressMap.kernel.direct.start + (at - base), in: KernelTables()) != nil else { return false }
        at += 4096
    }
    return true
}

// MARK: Mappings

/// Address space in the dynamic region, with frames or a device behind it, and an unmapped
/// page after it. It must be ended: ending waits, and a `deinit` has no context.
@frozen public struct Mapping: ~Copyable {
    /// Of the first byte that was asked for.
    public let start: Address<KernelVirtual>
    public let pages: Int
    private let holdsFrames: Bool

    private var first: UInt64 { start.rawValue & ~4095 }

    private init(start: Address<KernelVirtual>, pages: Int, holdsFrames: Bool) {
        self.start = start
        self.pages = pages
        self.holdsFrames = holdsFrames
    }

    /// Frames of one page each, read and written. They hold what was in them before.
    public static func memory<C: Context & ~Copyable>(pages: Int, _ context: inout C) throws(Errno) -> Mapping {
        guard pages > 0 else { throw .EINVAL }
        guard pages <= largestPages else { throw .ENOMEM }
        let slot = try takeSlots(order(forPages: pages), &context)
        let base = address(ofSlot: slot)
        let walker = KernelSpace.walker
        var tables = KernelTables()
        // All of it or none: the leaves are disabled, so no CPU sees one before all are there.
        for page in 0..<pages {
            do throws(Errno) {
                let frame = try allocateFrames(order: 0, .mapping)
                try walker.prepare(base + UInt64(page) * 4096, to: frame.first, Access(.readWrite), .normal, &tables)
                _ = frame.leak()
            } catch {
                walker.unmap(base, length: UInt64(page) * 4096, in: tables) { releaseFrame($0) }
                giveSlots(slot, order(forPages: pages), &context)
                throw error
            }
        }
        finish(base, pages)
        return Mapping(start: Address(base), pages: pages, holdsFrames: true)
    }

    /// A device's registers. `EINVAL` for an empty range, and for RAM: the direct map has it
    /// already, perhaps read-only, and one page must not have two memory types.
    public static func device<C: Context & ~Copyable>(
        _ range: PhysicalRange, _ type: MemoryType, _ context: inout C
    ) throws(Errno) -> Mapping {
        let offset = range.base.rawValue & 4095
        let (length, overflows) = range.size.addingReportingOverflow(offset + 4095)
        guard range.size > 0, !overflows else { throw .EINVAL }
        guard length / 4096 <= UInt64(largestPages) else { throw .ENOMEM }
        let pages = Int(length / 4096)
        let physical = range.base.rawValue - offset
        if holdsRAM(physical, pages) { throw .EINVAL }

        let slot = try takeSlots(order(forPages: pages), &context)
        let base = address(ofSlot: slot)
        let walker = KernelSpace.walker
        var tables = KernelTables()
        for page in 0..<pages {
            do throws(Errno) {
                try walker.prepare(base + UInt64(page) * 4096, to: Address(physical + UInt64(page) * 4096),
                                   Access(.readWrite), type, &tables)
            } catch {
                walker.unmap(base, length: UInt64(page) * 4096, in: tables)
                giveSlots(slot, order(forPages: pages), &context)
                throw error
            }
        }
        finish(base, pages)
        return Mapping(start: Address(base + offset), pages: pages, holdsFrames: false)
    }

    private static func finish(_ base: UInt64, _ pages: Int) {
        KernelSpace.walker.enable(base, length: UInt64(pages) * 4096, in: KernelTables())
        publish(PageRange(start: Address(base), pages: pages))
    }

    private static func holdsRAM(_ physical: UInt64, _ pages: Int) -> Bool {
        let walker = KernelSpace.walker
        let base = directMapBase.rawValue
        for page in 0..<pages {
            let at = physical &+ UInt64(page) * 4096
            guard at >= base, at - base < AddressMap.kernel.direct.size else { continue }
            if walker.lookUp(AddressMap.kernel.direct.start + (at - base), in: KernelTables()) != nil { return true }
        }
        return false
    }

    public consuming func end(_ context: inout Sleepable) {
        let base = first, length = UInt64(pages) * 4096
        let walker = KernelSpace.walker
        walker.disable(base, length: length, in: KernelTables())
        // Nothing may be used again before every CPU has answered.
        shootDown(PageRange(start: Address(base), pages: pages), &context)
        let frees = holdsFrames
        walker.unmap(base, length: length, in: KernelTables()) { if frees { releaseFrame($0) } }
        giveSlots(slot(of: base), order(forPages: pages), &context)
        discard self
    }

    /// Keeps the mapping for good: for memory that a CPU may still use.
    public consuming func leak() { discard self }

    deinit { dropped("a mapping", start) }
}

private func releaseFrame(_ first: Address<Physical>) {
    // Sound: the address that `leak` gave when it went into the page table, which no longer
    // has it. The block ends here.
    _ = unsafe FrameBlock(adopting: first, order: 0)
}

private func dropped(_ what: StaticString, _ address: Address<KernelVirtual>) {
    #if KANE_DEBUG
    panic("\(what) was dropped without its end, at \(address)")
    #else
    log("\(what) was dropped without its end, and is lost, at \(address)")
    #endif
}

// MARK: Stacks

private var cachedPerCPU: Int { 8 }
/// For each CPU, a count and the tops of up to 8 stacks, still mapped. A CPU's part is used
/// by that CPU only, with interrupts masked.
nonisolated(unsafe) private var stackCaches = InlineArray<2304, UInt64>(repeating: 0)

/// One CPU's words.
@safe private struct StackCache {
    private let words: UnsafeMutablePointer<UInt64>

    // Sound: only stored, and the caller vouches for them.
    @unsafe init(_ words: UnsafeMutablePointer<UInt64>) { unsafe self.words = words }

    var count: Int {
        // Sound: the first of the words that `init`'s caller gives.
        get { Int(unsafe words[0]) }
        // Sound: as above.
        nonmutating set { unsafe words[0] = UInt64(newValue) }
    }

    /// The tops, 0 to 7.
    subscript(_ index: Int) -> UInt64 {
        get {
            precondition(index < cachedPerCPU)
            // Sound: one of the words after the count.
            return unsafe words[index + 1]
        }
        nonmutating set {
            precondition(index < cachedPerCPU)
            // Sound: as above.
            unsafe words[index + 1] = newValue
        }
    }
}

private func withStackCache<R>(_ body: (StackCache) -> R) -> R {
    withInterruptsMasked { masked in
        let cpu = Int(cpuId(&masked))
        return withUnsafeMutablePointer(to: &stackCaches) { all in
            // Sound: the words of this CPU, which only it uses, and not from an interrupt
            // while it does.
            unsafe body(StackCache(UnsafeMutableRawPointer(all).assumingMemoryBound(to: UInt64.self) + cpu * (1 + cachedPerCPU)))
        }
    }
}

/// How many stacks the CPUs keep, mapped. Exact only while no CPU makes or ends one.
public func cachedStacks() -> Int {
    var count = 0
    withUnsafeMutablePointer(to: &stackCaches) { all in
        // Sound: the counts, one in each CPU's part. They are only read.
        let words = unsafe UnsafeMutableRawPointer(all).assumingMemoryBound(to: UInt64.self)
        // Sound: the same.
        for cpu in 0..<CpuSet.capacity { count += Int(unsafe words[cpu * (1 + cachedPerCPU)]) }
    }
    return count
}

/// A kernel stack of 16 KiB, with 16 KiB below it that are never mapped. It must be ended.
@frozen public struct Stack: ~Copyable {
    /// The stack's end, which is a slot's.
    public let top: Address<KernelVirtual>

    private static var pages: Int { 4 }
    private var bottom: UInt64 { top.rawValue - StackSlot.stackSize }

    /// The stack that `leak` gave the top of, and that nobody else will adopt.
    @unsafe public init(adopting top: Address<KernelVirtual>) { self.top = top }

    /// One of those that this CPU keeps, or a new one. It holds what was in it before.
    public static func make<C: Context & ~Copyable>(_ context: inout C) throws(Errno) -> Stack {
        let cached: UInt64 = withStackCache { cache in
            let count = cache.count
            if count == 0 { return 0 }
            cache.count = count - 1
            return cache[count - 1]
        }
        // Sound: the cache gives each top to one caller.
        if cached != 0 { return unsafe Stack(adopting: Address(cached)) }

        let slot = try takeSlots(0, &context)
        let bottom = address(ofSlot: slot) + StackSlot.size - StackSlot.stackSize
        let walker = KernelSpace.walker
        var tables = KernelTables()
        for page in 0..<pages {
            do throws(Errno) {
                let frame = try allocateFrames(order: 0, .stack)
                try walker.prepare(bottom + UInt64(page) * 4096, to: frame.first, Access(.readWrite), .normal, &tables)
                _ = frame.leak()
            } catch {
                walker.unmap(bottom, length: UInt64(page) * 4096, in: tables) { releaseFrame($0) }
                giveSlots(slot, 0, &context)
                throw error
            }
        }
        walker.enable(bottom, length: StackSlot.stackSize, in: tables)
        publish(PageRange(start: Address(bottom), pages: pages))
        // Sound: a new stack.
        return unsafe Stack(adopting: Address(bottom + StackSlot.stackSize))
    }

    /// Nothing runs on it any more.
    public consuming func end(_ context: inout Sleepable) {
        let top = top.rawValue, bottom = bottom
        discard self
        let isKept = withStackCache { cache in
            let count = cache.count
            if count == cachedPerCPU { return false }
            cache[count] = top
            cache.count = count + 1
            return true
        }
        if isKept { return }
        let walker = KernelSpace.walker
        walker.disable(bottom, length: StackSlot.stackSize, in: KernelTables())
        shootDown(PageRange(start: Address(bottom), pages: Stack.pages), &context)
        walker.unmap(bottom, length: StackSlot.stackSize, in: KernelTables()) { releaseFrame($0) }
        giveSlots(slot(of: bottom), 0, &context)
    }

    /// The stack now belongs to whoever writes the top down.
    public consuming func leak() -> Address<KernelVirtual> {
        let top = top
        discard self
        return top
    }

    deinit { dropped("a stack", top) }
}
