// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

// Zones and their slabs (docs/lld/kernel-memory.md, Zones). The CPUs' magazines, and the
// steps that allocate and free, are in Magazines.swift.

/// How a zone cuts frames into items.
public struct SlabShape: Equatable, BitwiseCopyable, Sendable {
    /// From one item to the next.
    public let stride: Int
    /// Of the block of frames.
    public let order: UInt8
    public let items: UInt32

    /// Items below 4 KiB: the smallest block of at most 32 KiB in which 8 fit and at most
    /// 1/8 is wasted. From 4 KiB on: one item for each block. Where there is no such block,
    /// the smallest that holds one. `alignment` is a power of two. Nil when no block of
    /// frames holds an item, or the numbers are none.
    public init?(size: Int, alignment: Int) {
        guard size > 0, size <= 4096 << 12, alignment > 0, alignment <= 4096 << 12,
              alignment & (alignment - 1) == 0 else { return nil }
        // A free item holds a 32-bit index, and the debug build fills it in words.
        let step = max(alignment, 4)
        let stride = (size + step - 1) & ~(step - 1)
        guard stride <= 4096 << 12 else { return nil }
        var smallest: UInt8 = 0
        while 4096 << Int(smallest) < stride { smallest += 1 }
        var order = smallest
        if stride < 4096 {
            var tried: UInt8 = 0
            while tried <= 3 {
                let block = 4096 << Int(tried), count = block / stride
                if count >= 8, block - count * stride <= block / 8 {
                    order = tried
                    break
                }
                tried += 1
            }
        }
        self.stride = stride
        self.order = order
        items = stride < 4096 ? UInt32((4096 << Int(order)) / stride) : 1
    }

    /// A zone fills a magazine to this. Zones above 8 KiB have no CPU caches.
    public var magazineCapacity: Int { stride > 8192 ? 0 : min(Magazine.capacity, 32768 / stride) }
}

/// The zones behind `memory_allocate`.
public enum GeneralZones {
    public static var count: Int { 20 }

    public static func size(_ index: Int) -> Int {
        let sizes: InlineArray<20, Int> = [
            16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 8192, 16384, 32768, 65536,
        ]
        return sizes[index]
    }

    /// An item is aligned to the largest power of two that divides its size.
    public static func alignment(_ index: Int) -> Int { size(index) & -size(index) }

    /// The smallest zone whose size and alignment are both enough. Nil when there is none.
    public static func index(size: Int, alignment: Int) -> Int? {
        guard size > 0, alignment > 0 else { return nil }
        for index in 0..<count where Self.size(index) >= size && Self.alignment(index) >= alignment { return index }
        return nil
    }
}

/// What is found wrong. The kernel panics, and a test records it.
public enum ZoneFault: Equatable, Sendable {
    /// The address is in no slab of this zone, or not where an item begins.
    case notOfZone
    case freedTwice
    /// Something beyond the size that was asked for was written.
    case overrun
    /// A free item was written.
    case usedAfterFree
}

/// The allocations that the debug build makes fail: the n-th from `start` on, or each
/// n-th.
public struct FailureSchedule: ~Copyable {
    private let number = Atomic<UInt64>(0)
    private let isEvery = Atomic<Bool>(false)
    private let asked = Atomic<UInt64>(0)
    private let refusals = Atomic<UInt64>(0)

    /// Always inlined: only then is a global one plain data.
    @inline(__always) public init() {}

    /// 0 stops it. The counts begin again.
    public func start(_ number: UInt64, every: Bool) {
        // Relaxed, here and below: only numbers, and no order between CPUs is meant.
        self.number.store(0, ordering: .relaxed)
        isEvery.store(every, ordering: .relaxed)
        asked.store(0, ordering: .relaxed)
        refusals.store(0, ordering: .relaxed)
        self.number.store(number, ordering: .relaxed)
    }

    public func refuses() -> Bool {
        let number = number.load(ordering: .relaxed)
        if number == 0 { return false }
        let this = asked.wrappingAdd(1, ordering: .relaxed).newValue
        guard isEvery.load(ordering: .relaxed) ? this % number == 0 : this == number else { return false }
        refusals.wrappingAdd(1, ordering: .relaxed)
        return true
    }

    public var refused: UInt64 { refusals.load(ordering: .relaxed) }
}

/// What the debug build writes into items.
public enum ItemFill {
    /// A free item, as stock does.
    public static var free: UInt32 { 0xdead_c0de }
    /// What was asked for, until its owner writes it.
    public static var fresh: UInt32 { 0xbaad_f00d }
    /// What an item has beyond that.
    public static var tail: UInt32 { 0x5a5a_5a5a }

    /// The byte of the pattern at this offset of the item.
    private static func byte(_ pattern: UInt32, _ offset: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: pattern >> UInt32(8 * (offset & 3)))
    }

    /// `range` is of offsets in the item, all of which can be written.
    @unsafe public static func write(_ item: UnsafeMutableRawPointer, _ range: Range<Int>, _ pattern: UInt32) {
        // Sound: the caller's promise.
        for offset in range { unsafe item.storeBytes(of: byte(pattern, offset), toByteOffset: offset, as: UInt8.self) }
    }

    @unsafe public static func isWritten(_ item: UnsafeMutableRawPointer, _ range: Range<Int>, _ pattern: UInt32) -> Bool {
        // Sound: the caller's promise.
        for offset in range where unsafe item.load(fromByteOffset: offset, as: UInt8.self) != byte(pattern, offset) {
            return false
        }
        return true
    }
}

/// What a zone needs beside its world: frames, their records, and the items' memory. A slab
/// is named by a number, and `UInt32.max` is none.
public protocol ZoneStore {
    associatedtype World: MemoryWorld

    // With no lock held. They may be called where an interrupt handler allocates.

    /// Frames for a slab of this zone, which `holder` then knows. Nil when there are none.
    func makeSlab(_ zone: UInt32, _ shape: SlabShape) -> UInt32?
    func endSlab(_ slab: UInt32, _ zone: UInt32, _ shape: SlabShape)
    /// An item of the magazines' zone. Nil when there is no memory.
    func makeMagazine() -> Magazine?
    /// The zone and the slab of this address. Nil when it is in no slab.
    func holder(of item: UInt64) -> (zone: UInt32, slab: UInt32)?
    /// The address of the slab's first byte.
    func base(of slab: UInt32) -> UInt64

    // A slab's bookkeeping, and its free items. The zone's lock guards them, and a slab
    // that no other code knows yet needs none.

    func slabWord(_ slab: UInt32) -> UInt64
    func setSlabWord(_ slab: UInt32, _ to: UInt64)
    func next(_ slab: UInt32) -> UInt32
    func setNext(_ slab: UInt32, _ to: UInt32)
    func previous(_ slab: UInt32) -> UInt32
    func setPrevious(_ slab: UInt32, _ to: UInt32)
    /// A free item holds the index of the next one.
    func nextFree(_ item: UInt64) -> UInt32
    func setNextFree(_ item: UInt64, _ index: UInt32)

    // What the debug checks do with an item that is the caller's alone.

    func write(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32)
    func isWritten(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) -> Bool

    /// What this CPU keeps of this zone. Nil when it has no caches.
    func cache(_ cpu: Int, _ zone: UInt32) -> UnsafeMutablePointer<CpuCache<World>>?
    /// How many CPUs have caches.
    var cachedCpus: Int { get }
    /// Whether this allocation is one that is made to fail.
    func isRefused() -> Bool
    func fault(_ fault: ZoneFault, _ item: UInt64, _ zone: StaticString, _ id: UInt32)
}

/// One zone: its slabs, and the magazines that no CPU has. Its lock guards all the words.
public struct ZoneCore<W: MemoryWorld>: ~Copyable {
    static var none: UInt32 { .max }
    /// Empty slabs that a zone keeps.
    static var emptyLimit: UInt64 { 2 }

    public let name: StaticString
    public let id: UInt32
    public let shape: SlabShape
    /// The size that the zone was made for.
    public let size: Int
    /// Items in a magazine. 0: no CPU caches.
    public let capacity: Int
    /// The debug build's fill and checks.
    public let checks: Bool

    let lock: W.Lock
    /// Slabs with a free item, as a list.
    let partial: W.Plain
    let emptySlabs: W.Plain
    let slabs: W.Plain
    /// Items that are not in their slab.
    let used: W.Plain
    /// Magazines, full and empty, each as a list.
    let full: W.Plain
    let fullCount: W.Plain
    let empty: W.Plain
    /// Of CPUs without caches.
    let allocations: W.Plain
    let frees: W.Plain
    let failures: W.Plain

    public init(_ world: W, name: StaticString, id: UInt32, shape: SlabShape, size: Int, capacity: Int, checks: Bool,
                rank: LockRank = .zone) {
        self.name = name
        self.id = id
        self.shape = shape
        self.size = size
        self.capacity = capacity
        self.checks = checks
        lock = world.makeLock(name, rank)
        partial = world.makePlain("partial", UInt64(UInt32.max))
        emptySlabs = world.makePlain("empty slabs", 0)
        slabs = world.makePlain("slabs", 0)
        used = world.makePlain("used", 0)
        full = world.makePlain("full", 0)
        fullCount = world.makePlain("full count", 0)
        empty = world.makePlain("empty", 0)
        allocations = world.makePlain("allocations", 0)
        frees = world.makePlain("frees", 0)
        failures = world.makePlain("failures", 0)
    }

    func item<S: ZoneStore>(_ store: S, _ slab: UInt32, _ index: UInt32) -> UInt64 {
        store.base(of: slab) + UInt64(index) * UInt64(shape.stride)
    }

    /// Chains the items of a new slab. Nobody else knows it yet.
    func prepare<S: ZoneStore>(_ store: S, _ slab: UInt32) {
        for index in 0..<shape.items {
            let item = item(store, slab, index)
            if checks { store.write(item, 0..<shape.stride, ItemFill.free) }
            store.setNextFree(item, index + 1 < shape.items ? index + 1 : Self.none)
        }
        store.setSlabWord(slab, 0)
    }

    private func link<S: ZoneStore>(_ store: S, _ slab: UInt32) {
        let head = UInt32(truncatingIfNeeded: partial.load())
        store.setPrevious(slab, Self.none)
        store.setNext(slab, head)
        if head != Self.none { store.setPrevious(head, slab) }
        partial.store(UInt64(slab))
    }

    private func unlink<S: ZoneStore>(_ store: S, _ slab: UInt32) {
        let next = store.next(slab), previous = store.previous(slab)
        if next != Self.none { store.setPrevious(next, previous) }
        if previous == Self.none { partial.store(UInt64(next)) } else { store.setNext(previous, next) }
    }

    /// Under the lock.
    func add<S: ZoneStore>(_ store: S, _ slab: UInt32) {
        link(store, slab)
        slabs.store(slabs.load() + 1)
        emptySlabs.store(emptySlabs.load() + 1)
    }

    /// Under the lock. 0 when no slab has an item.
    func takeFromSlab<S: ZoneStore>(_ store: S) -> UInt64 {
        let slab = UInt32(truncatingIfNeeded: partial.load())
        if slab == Self.none { return 0 }
        let word = store.slabWord(slab)
        let inUse = word >> 32
        let item = item(store, slab, UInt32(truncatingIfNeeded: word))
        let next = store.nextFree(item)
        // The whole item is as a free one again.
        if checks { store.write(item, 0..<4, ItemFill.free) }
        store.setSlabWord(slab, UInt64(next) | (inUse + 1) << 32)
        if inUse == 0 { emptySlabs.store(emptySlabs.load() - 1) }
        if next == Self.none { unlink(store, slab) }
        used.store(used.load() + 1)
        return item
    }

    /// Under the lock. An empty slab beyond those that are kept goes to the front of
    /// `ended`, which the caller ends once the lock is released.
    func putIntoSlab<S: ZoneStore>(_ store: S, _ item: UInt64, _ ended: inout UInt32) {
        guard let (_, slab) = store.holder(of: item) else { return store.fault(.notOfZone, item, name, id) }
        let word = store.slabWord(slab)
        let free = UInt32(truncatingIfNeeded: word)
        let inUse = (word >> 32) - 1
        store.setNextFree(item, free)
        store.setSlabWord(slab, (item - store.base(of: slab)) / UInt64(shape.stride) | inUse << 32)
        used.store(used.load() - 1)
        if free == Self.none { link(store, slab) }
        guard inUse == 0 else { return }
        if emptySlabs.load() < Self.emptyLimit {
            emptySlabs.store(emptySlabs.load() + 1)
        } else {
            unlink(store, slab)
            slabs.store(slabs.load() - 1)
            store.setNext(slab, ended)
            ended = slab
        }
    }

    /// With no lock held.
    func end<S: ZoneStore>(_ store: S, _ ended: UInt32) {
        var slab = ended
        while slab != Self.none {
            let next = store.next(slab)
            store.endSlab(slab, id, shape)
            slab = next
        }
    }

    /// Whether an item begins at this address.
    func owns<S: ZoneStore>(_ store: S, _ item: UInt64) -> Bool {
        guard let (zone, slab) = store.holder(of: item), zone == id, item >= store.base(of: slab) else { return false }
        let offset = item - store.base(of: slab)
        return offset % UInt64(shape.stride) == 0 && offset / UInt64(shape.stride) < UInt64(shape.items)
    }
}
