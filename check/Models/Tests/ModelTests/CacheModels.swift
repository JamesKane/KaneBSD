// SPDX-License-Identifier: BSD-2-Clause
// The model "CPU caches" of docs/lld/kernel-memory.md, Tests: the kernel's zone and magazine
// code, with a store of a few items.
//
// Each item is a slab of its own, so a new slab is short to prepare. Magazines hold one item
// or two. New slabs and magazines come from a counter, not from frames or from the
// magazines' zone.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

/// What a zone holds as a model begins. Items are the numbers of their slabs, magazines count
/// from 1.
private struct Stock {
    var capacity = 1
    /// By CPU. 0: none.
    var loaded: [UInt64] = [0, 0]
    var previous: [UInt64] = [0, 0]
    var contents: [Int: [Int]] = [:]
    /// The magazines on the zone's lists.
    var full: [Int] = []
    var empty: [Int] = []
    /// Slabs with their item in them.
    var free: [Int] = []
    /// Items that threads and handlers have.
    var held: [Int] = []
}

private let slabLimit = 12
private let magazineLimit = 10

/// Which of the zone's ways a model took, in any of its executions. A model that passes
/// without having gone a way says nothing about it.
private final class Ways {
    var taken: Set<String> = []
}

private final class Zoned: ZoneStore {
    typealias World = CheckedWorld

    let model: Model
    let world: CheckedWorld
    var ways: Ways?
    let magazines: Magazines
    private let zonePlace = UnsafeMutablePointer<ZoneCore<CheckedWorld>>.allocate(capacity: 1)
    private var caches: [UnsafeMutablePointer<CpuCache<CheckedWorld>>] = []
    private var slabWords: [Check.Plain<UInt64>] = []
    private var nexts: [Check.Plain<UInt64>] = []
    private var previouses: [Check.Plain<UInt64>] = []
    private var freeLinks: [Check.Plain<UInt64>] = []
    private let slabsMade: Ghost
    private let magazinesMade: Ghost
    private var ended: [Ghost] = []
    private var owned: [Ghost] = []
    private var fullAtStart: UInt64 = 0

    private static func address(_ slab: Int) -> UInt64 { 0x10000 + UInt64(slab) * 4096 }
    private static func slab(_ item: UInt64) -> Int { Int((item - 0x10000) / 4096) }
    private var cpus: Int { caches.count }

    init(_ model: Model, _ stock: Stock) {
        self.model = model
        world = CheckedWorld(model)
        let none = UInt64(UInt32.max)
        var items: [Int: [UInt64]] = [:], links: [Int: UInt64] = [:]
        for (magazine, slabs) in stock.contents { items[magazine] = slabs.map(Self.address) }
        for list in [stock.full, stock.empty] {
            for (one, next) in zip(list, list.dropFirst()) { links[one] = UInt64(next) }
        }
        magazines = Magazines.make(world, count: magazineLimit, capacity: stock.capacity, contents: items, links: links)
        let cached = stock.contents.values.reduce(0) { $0 + $1.count }
        let slabs = stock.free.count + cached + stock.held.count
        world.presets = [
            "partial#0": stock.free.first.map { UInt64($0) } ?? none, "slabs#0": UInt64(slabs),
            "empty slabs#0": UInt64(stock.free.count), "used#0": UInt64(cached + stock.held.count),
            "full#0": UInt64(stock.full.first ?? 0), "full count#0": UInt64(stock.full.count),
            "empty#0": UInt64(stock.empty.first ?? 0),
        ]
        for cpu in stock.loaded.indices {
            world.presets["loaded#\(cpu)"] = stock.loaded[cpu]
            world.presets["previous#\(cpu)"] = stock.previous[cpu]
        }
        for slab in 0..<slabLimit {
            let place = stock.free.firstIndex(of: slab)
            let next = place.flatMap { $0 + 1 < stock.free.count ? UInt64(stock.free[$0 + 1]) : nil } ?? none
            let previous = place.flatMap { $0 > 0 ? UInt64(stock.free[$0 - 1]) : nil } ?? none
            // A slab of one item: the free one's index, then how many are in use.
            slabWords.append(model.plain("slab \(slab) word", place != nil ? 0 : none | 1 << 32))
            nexts.append(model.plain("slab \(slab) next", next))
            previouses.append(model.plain("slab \(slab) previous", previous))
            freeLinks.append(model.plain("item \(slab) link", none))
            ended.append(model.ghost())
            owned.append(model.ghost(stock.held.contains(slab) ? 1 : 0))
        }
        slabsMade = model.ghost(UInt64(slabs))
        magazinesMade = model.ghost(UInt64(stock.contents.keys.max() ?? 0))
        let shape = SlabShape(size: 4096, alignment: 8)!
        zonePlace.initialize(to: ZoneCore(
            world, name: "zone", id: 0, shape: shape, size: 4096, capacity: stock.capacity, checks: false))
        for _ in stock.loaded {
            let cache = UnsafeMutablePointer<CpuCache<CheckedWorld>>.allocate(capacity: 1)
            cache.initialize(to: CpuCache(world))
            caches.append(cache)
        }
        fullAtStart = UInt64(stock.full.first ?? 0)
        model.atEnd { [unowned self] in wrong() }
        model.atDrop { [self] in drop() }
    }

    private func drop() {
        zonePlace.deinitialize(count: 1)
        zonePlace.deallocate()
        for cache in caches {
            cache.deinitialize(count: 1)
            cache.deallocate()
        }
        (caches, slabWords, nexts, previouses, freeLinks, ended, owned) = ([], [], [], [], [], [], [])
    }

    // MARK: What threads and handlers do

    func allocate() -> Int {
        let item = zonePlace.pointee.allocate(world, self, asked: 4096)
        guard item != 0 else {
            model.expect(false, "no item")
            return 0
        }
        let slab = Self.slab(item)
        model.expect(owned[slab].load() == 0, "item \(slab) is handed out twice")
        owned[slab].store(1)
        return slab
    }

    func free(_ slab: Int) {
        owned[slab].store(0)
        if model.mutated("the swap after the item is put") {
            freeSwappingLate(Self.address(slab))
        } else {
            zonePlace.pointee.free(world, self, Self.address(slab), asked: 4096)
        }
    }

    /// PLANTED, a copy of `ZoneCore.intoMagazines` and of what `free` does around it, with one
    /// step changed: the item is put before the magazines are swapped, not after. What the
    /// copy does not do is left to the kernel's `free`. (With the same change on the side that
    /// allocates, an empty magazine's count would go below 0, and the code would trap.)
    private func freeSwappingLate(_ item: UInt64) {
        let isDone: Bool = world.masked { masked in
            let cache = caches[world.cpu(&masked)]
            let loaded = Magazine(cache.pointee.loaded.load())
            if loaded != .none, loaded.count(world) < zonePlace.pointee.capacity {
                loaded.push(world, item)
            } else {
                let previous = Magazine(cache.pointee.previous.load())
                guard previous != .none, previous.count(world) < zonePlace.pointee.capacity else { return false }
                // CHANGED: this line was after the two stores, and put into `previous`.
                loaded.push(world, item)
                cache.pointee.loaded.store(previous.rawValue)
                cache.pointee.previous.store(loaded.rawValue)
            }
            cache.pointee.frees.store(cache.pointee.frees.load() + 1)
            return true
        }
        if !isDone { zonePlace.pointee.free(world, self, item, asked: 4096) }
    }

    /// An interrupt on each of `cpus`, once, that does `body`.
    func interrupt(_ cpus: [Int], _ body: @escaping (Zoned, Int) -> Void) {
        for cpu in cpus {
            model.interrupt(onCPU: cpu, times: 1) { [unowned self] in magazines.inHandler { body(self, cpu) } }
        }
    }

    // MARK: The last look

    /// Every magazine and every item is in one place, and the numbers agree.
    private func wrong() -> String? {
        // The first magazine of the full list is another than at the beginning: an exchange.
        if zonePlace.pointee.full.value != fullAtStart { ways?.taken.insert("full list changed") }
        var places = [Int](repeating: 0, count: magazineLimit + 1)
        var items = [Int](repeating: 0, count: slabLimit)
        var cached = 0
        func look(_ magazine: Int, _ what: String, count wanted: Int?) -> String? {
            places[magazine] += 1
            if places[magazine] > 1 { return "magazine \(magazine) is in two places" }
            let contents = magazines.contents(magazine)
            if let wanted, contents.count != wanted { return "\(what) magazine \(magazine) has \(contents.count) items" }
            if contents.count > magazines.capacity { return "magazine \(magazine) has \(contents.count) items" }
            for item in contents.items { items[Self.slab(item)] += 1 }
            cached += contents.count
            return nil
        }
        for (head, count) in [(zonePlace.pointee.full.value, magazines.capacity), (zonePlace.pointee.empty.value, 0)] {
            var magazine = Int(head), length = 0
            while magazine != 0 {
                if let why = look(magazine, "a listed", count: count) { return why }
                length += 1
                magazine = Int(magazines.contents(magazine).link)
            }
            if count != 0, UInt64(length) != zonePlace.pointee.fullCount.value {
                return "\(length) full magazines, counted as \(zonePlace.pointee.fullCount.value)"
            }
        }
        for cache in caches {
            for magazine in [Int(cache.pointee.loaded.value), Int(cache.pointee.previous.value)] where magazine != 0 {
                if let why = look(magazine, "a CPU's", count: nil) { return why }
            }
        }
        for magazine in 1..<Int(magazinesMade.load()) + 1 where places[magazine] != 1 { return "magazine \(magazine) is lost" }

        var slab = UInt64(zonePlace.pointee.partial.value), listed = 0
        while slab != UInt64(UInt32.max), listed <= slabLimit {
            items[Int(slab)] += 1
            listed += 1
            slab = nexts[Int(slab)].value
        }
        var held = 0
        for slab in 0..<Int(slabsMade.load()) {
            if owned[slab].load() == 1 {
                items[slab] += 1
                held += 1
            }
            let wanted = ended[slab].load() == 1 ? 0 : 1
            if items[slab] != wanted { return "item \(slab) is in \(items[slab]) places" }
        }
        if zonePlace.pointee.used.value != UInt64(cached + held) {
            return "\(zonePlace.pointee.used.value) items out of their slabs, of which \(cached) are cached and \(held) held"
        }
        return nil
    }

    // MARK: The store

    func makeSlab(_ zone: UInt32, _ shape: SlabShape) -> UInt32? {
        let slab = slabsMade.load()
        guard slab < slabLimit else { return nil }
        slabsMade.store(slab + 1)
        ways?.taken.insert("new slab")
        return UInt32(slab)
    }
    func endSlab(_ slab: UInt32, _ zone: UInt32, _ shape: SlabShape) {
        ways?.taken.insert("slab ended")
        ended[Int(slab)].store(1)
    }
    func makeMagazine() -> Magazine? {
        let made = magazinesMade.load()
        guard made < magazineLimit else { return nil }
        magazinesMade.store(made + 1)
        ways?.taken.insert("new magazine")
        magazines.madeMagazine()
        return Magazine(made + 1)
    }
    func holder(of item: UInt64) -> (zone: UInt32, slab: UInt32)? { (0, UInt32(Self.slab(item))) }
    func base(of slab: UInt32) -> UInt64 { Self.address(Int(slab)) }
    func slabWord(_ slab: UInt32) -> UInt64 { slabWords[Int(slab)].load() }
    func setSlabWord(_ slab: UInt32, _ to: UInt64) { slabWords[Int(slab)].store(to) }
    func next(_ slab: UInt32) -> UInt32 { UInt32(nexts[Int(slab)].load()) }
    func setNext(_ slab: UInt32, _ to: UInt32) { nexts[Int(slab)].store(UInt64(to)) }
    func previous(_ slab: UInt32) -> UInt32 { UInt32(previouses[Int(slab)].load()) }
    func setPrevious(_ slab: UInt32, _ to: UInt32) { previouses[Int(slab)].store(UInt64(to)) }
    func nextFree(_ item: UInt64) -> UInt32 { UInt32(freeLinks[Self.slab(item)].load()) }
    func setNextFree(_ item: UInt64, _ index: UInt32) { freeLinks[Self.slab(item)].store(UInt64(index)) }
    func write(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) {}
    func isWritten(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) -> Bool { true }
    func cache(_ cpu: Int, _ zone: UInt32) -> UnsafeMutablePointer<CpuCache<CheckedWorld>>? { caches[cpu] }
    var cachedCpus: Int { cpus }
    func isRefused() -> Bool { false }
    func fault(_ fault: ZoneFault, _ item: UInt64, _ zone: StaticString, _ id: UInt32) {
        model.expect(false, "\(fault) at item \(Self.slab(item))")
    }
}

/// Two CPUs share a zone, and an interrupt on each of `interrupted` allocates and frees,
/// once, wherever it comes.
private func shared(_ stock: Stock, interrupted: [Int] = [0, 1], ways: Ways? = nil,
                    first: @escaping (Zoned) -> Void, second: @escaping (Zoned) -> Void) -> (Model) -> Void {
    { model in
        let zoned = Zoned(model, stock)
        zoned.ways = ways
        model.thread("first") { first(zoned) }
        model.thread("second") { second(zoned) }
        zoned.interrupt(interrupted) { zoned, _ in zoned.free(zoned.allocate()) }
    }
}

/// Thread `t` begins on CPU 0, where an interrupt may make it move: `u` then runs there, and
/// CPU 1 goes on with `t`.
private func moving(_ stock: Stock, ways: Ways? = nil, _ work: @escaping (Zoned) -> Void, other: @escaping (Zoned) -> Void) -> (Model) -> Void {
    { model in
        let zoned = Zoned(model, stock)
        zoned.ways = ways
        // 1: `t` was preempted and may be taken. 2: it never was.
        let free: Check.Atomic<UInt32> = model.atomic("free")
        let t = 0, u = 1, v = 2
        _ = model.stoppedThread("t") {
            work(zoned)
            model.disableInterrupts()
            if model.currentCPU() == 1 { model.exit(to: v) }
            free.store(2, ordering: .releasing)
        }
        _ = model.stoppedThread("u", mayRemain: { free.value == 2 }) {
            free.store(1, ordering: .releasing)
            model.enableInterrupts()
            other(zoned)
        }
        _ = model.stoppedThread("v") {
            if free.wait(ordering: .acquiring, until: { $0 != 0 }) == 1 {
                model.disableInterrupts()
                model.switchTo(t)
            }
        }
        model.makeCPU(first: t)
        model.makeCPU(first: v)
        model.interrupt(onCPU: 0, times: 1) {}
        model.afterInterrupt { if model.currentThread() == t { model.switchTo(u) } }
    }
}

private func allocateTwice(_ zoned: Zoned) {
    let one = zoned.allocate(), two = zoned.allocate()
    zoned.free(one)
    zoned.free(two)
}

private func once(_ zoned: Zoned) { zoned.free(zoned.allocate()) }

/// Both CPUs have something cached, CPU 1 nothing at hand, and the zone a full magazine: the
/// swaps and the exchange of an empty magazine for a full one.
private let stocked = Stock(loaded: [1, 3], previous: [2, 0], contents: [1: [0], 2: [], 3: [], 4: [1]], full: [4])

/// Nothing at all: new slabs, new magazines, and what begins again after them.
private let bare = Stock()

/// The zone has as many full magazines as it keeps, and each CPU has two full ones, so a
/// free puts a magazine's item back into its slab. The zone has two empty slabs, so the slab
/// is ended.
private let brimming = Stock(
    loaded: [1, 3], previous: [2, 4], contents: [1: [0], 2: [1], 3: [2], 4: [3], 5: [4], 6: [5], 7: [6], 8: [7]],
    full: [5, 6, 7, 8], free: [8, 9], held: [10, 11])

/// Each thread has items to free and the CPUs have no magazines.
private let toFree = Stock(held: [0, 1, 2])

@Suite struct CacheModels {
    @Test func twoCPUsShareAZone() {
        let ways = Ways()
        verify("stocked", nil, shared(stocked, ways: ways, first: allocateTwice, second: once))
        #expect(ways.taken.isSuperset(of: ["full list changed", "new slab"]), "\(ways.taken)")
        ways.taken = []
        verify("bare", nil, shared(bare, interrupted: [0], ways: ways, first: once, second: { _ = $0.allocate() }))
        #expect(ways.taken.isSuperset(of: ["new magazine", "new slab"]), "\(ways.taken)")
        ways.taken = []
        verify("brimming", nil, shared(brimming, ways: ways, first: { $0.free(10) }, second: { $0.free(11) }))
        #expect(ways.taken.contains("slab ended"), "\(ways.taken)")
        var two = stocked
        two.capacity = 2
        two.contents = [1: [0, 2], 2: [], 3: [3], 4: [1, 4]]
        verify("magazines of two", nil, shared(two, first: allocateTwice, second: allocateTwice))
    }

    @Test func aThreadThatMoves() {
        verify("moving, stocked", nil, moving(stocked, allocateTwice, other: once))
        verify("moving, bare", nil, moving(bare, once, other: once))
        verify("moving, freeing", nil, moving(toFree, { $0.free(0); $0.free(1) }, other: { $0.free(2) }))
    }

    @Test func plantedBugsAreFound() {
        verify("stocked", .race, plant: "not masked", shared(stocked, first: allocateTwice, second: once))
        verify("moving", .race, plant: "the CPU read before masking", moving(stocked, allocateTwice, other: once))
        verify("stocked", .assertion, plant: "a magazine put back twice", shared(stocked, first: allocateTwice, second: once))
        var held = stocked
        held.held = [2]
        held.contents = [1: [0], 2: [], 3: [], 4: [1]]
        verify("freeing", .assertion, plant: "the swap after the item is put", shared(held, first: { $0.free(2) }, second: once))
        verify("freeing", .assertion, plant: "a magazine used after interrupts were on",
               moving(toFree, { $0.free(0); $0.free(1) }, other: { $0.free(2) }))
    }
}
