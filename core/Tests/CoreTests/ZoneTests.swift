// SPDX-License-Identifier: BSD-2-Clause
import Arch
@testable import Core
import KernelFoundation
import Testing

/// A world with one thread. It says which CPU it runs on, and checks the order of locks.
final class SingleWorld {
    var cpu = 0
    var held: [LockRank] = []
    var isMasked = 0
}

private final class Box { var value: UInt64; init(_ value: UInt64) { self.value = value } }

struct ZoneWorld: MemoryWorld {
    let state: SingleWorld

    struct Word: AtomicWord {
        fileprivate let box: Box
        func load(_ order: LoadOrder) -> UInt64 { box.value }
        func store(_ value: UInt64, _ order: StoreOrder) { box.value = value }
        func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { defer { box.value = value }; return box.value }
        func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { defer { box.value &+= value }; return box.value }
        func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { defer { box.value &-= value }; return box.value }
        func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { defer { box.value |= bits }; return box.value }
        func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { defer { box.value &= bits }; return box.value }
        func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
            if box.value != expected { return false }
            box.value = value
            return true
        }
    }
    struct Plain: PlainWord {
        fileprivate let box: Box
        func load() -> UInt64 { box.value }
        func store(_ value: UInt64) { box.value = value }
    }
    struct Lock { let rank: LockRank }

    func makeWord(_ name: StaticString, _ value: UInt64) -> Word { Word(box: Box(value)) }
    func makePlain(_ name: StaticString, _ value: UInt64) -> Plain { Plain(box: Box(value)) }
    func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock { Lock(rank: rank) }

    func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        let rank = lock.rank
        precondition(state.held.allSatisfy { $0.rawValue < rank.rawValue })
        state.held.append(rank)
        defer { state.held.removeLast() }
        var spinning = Spinning()
        return body(&spinning)
    }
    func masked<R>(_ body: (inout Masked) -> R) -> R {
        state.isMasked += 1
        defer { state.isMasked -= 1 }
        return withInterruptsMasked { (masked: inout Masked) in body(&masked) }
    }
    func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R {
        var pinned = Pinned()
        return body(&pinned)
    }
    func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int { state.cpu }
    func cpuHint() -> Int { state.cpu }
    func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool) { precondition(isDone(word.box.value)) }
    func fence() {}
    func interrupt(_ cpu: Int, _ kind: InterCpu) {}

    func invalidateHere(_ range: PageRange) {}
    func invalidateHere() {}
    var remoteInvalidation: RemoteInvalidation { .direct }
    func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {}
    func invalidateUserHere(_ start: UInt64, pages: Int) {}
    func invalidateUserOthers(_ start: UInt64, pages: Int, _ cpus: CpuSet) {}
    func hasUserRoot(_ root: UInt64) -> Bool { false }

    private func place(_ magazine: Magazine, _ word: Int) -> UnsafeMutablePointer<UInt64> {
        precondition(word >= 0 && word < 64)
        return UnsafeMutablePointer(bitPattern: UInt(magazine.rawValue) + UInt(word) * 8)!
    }
    func load(_ magazine: Magazine, _ word: Int) -> UInt64 { place(magazine, word).pointee }
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) { place(magazine, word).pointee = value }
}

/// Zones over real memory and real frame records.
final class ZoneMachine: ZoneStore {
    typealias World = ZoneWorld
    static let magazineZone: UInt32 = 0

    let arena: Arena
    let world = ZoneWorld(state: SingleWorld())
    var lists: FrameLists
    private var cores: [UnsafeMutablePointer<ZoneCore<ZoneWorld>>] = []
    private var caches: [Int: UnsafeMutablePointer<CpuCache<ZoneWorld>>] = [:]
    var cpus = 2
    var faults: [ZoneFault] = []
    var isOutOfMagazines = false
    var refusals = 0

    init(pages: Int = 4096) {
        arena = Arena(pages: pages)
        lists = arena.lists()
        let magazines = add(size: 512, alignment: 512, capacity: 0, checks: false, rank: .magazineZone)
        precondition(magazines == Self.magazineZone)
    }

    deinit {
        for core in cores {
            core.deinitialize(count: 1)
            core.deallocate()
        }
        for cache in caches.values {
            cache.deinitialize(count: 1)
            cache.deallocate()
        }
    }

    func add(size: Int, alignment: Int = 8, capacity: Int? = nil, checks: Bool = true, rank: LockRank = .zone) -> UInt32 {
        let shape = SlabShape(size: size, alignment: alignment)!
        let id = UInt32(cores.count)
        let core = UnsafeMutablePointer<ZoneCore<ZoneWorld>>.allocate(capacity: 1)
        core.initialize(to: ZoneCore(world, name: "test", id: id, shape: shape, size: size,
                                     capacity: capacity ?? shape.magazineCapacity, checks: checks, rank: rank))
        cores.append(core)
        return id
    }

    func allocate(_ zone: UInt32) -> UInt64 {
        cores[Int(zone)].pointee.allocate(world, self, asked: cores[Int(zone)].pointee.size)
    }
    func free(_ zone: UInt32, _ item: UInt64) {
        cores[Int(zone)].pointee.free(world, self, item, asked: cores[Int(zone)].pointee.size)
    }
    func counts(_ zone: UInt32) -> ZoneCounts { cores[Int(zone)].pointee.counts(world, self) }
    func shape(_ zone: UInt32) -> SlabShape { cores[Int(zone)].pointee.shape }

    /// What holds for every zone, and for the frames, whenever nobody is inside.
    func check() {
        var slabFrames: UInt64 = 0
        for zone in 0..<UInt32(cores.count) {
            let counts = counts(zone)
            #expect(counts.used == counts.cached + counts.allocations - counts.frees, "zone \(zone)")
            slabFrames += counts.slabs << UInt64(shape(zone).order)
        }
        #expect(lists.free + slabFrames == lists.total)
        #expect(world.state.held.isEmpty && world.state.isMasked == 0)
    }

    private func pointer(_ address: UInt64) -> UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: UInt(address))! }
    private var table: FrameTable { arena.table }

    func makeSlab(_ zone: UInt32, _ shape: SlabShape) -> UInt32? {
        #expect(world.state.held.isEmpty && world.state.isMasked == 0)
        guard let first = lists.take(shape.order) else { return nil }
        table.claim(first, order: shape.order, .slab)
        table.makeSlab(first, order: shape.order, zone: zone)
        return first
    }
    func endSlab(_ slab: UInt32, _ zone: UInt32, _ shape: SlabShape) {
        #expect(world.state.held.isEmpty && world.state.isMasked == 0)
        table.endSlab(slab, order: shape.order, zone: zone)
        table.release(slab, order: shape.order)
        lists.give(slab, order: shape.order)
    }
    func makeMagazine() -> Magazine? {
        #expect(world.state.held.isEmpty && world.state.isMasked == 0)
        if isOutOfMagazines { return nil }
        let item = allocate(Self.magazineZone)
        return item == 0 ? nil : Magazine(item)
    }
    func holder(of item: UInt64) -> (zone: UInt32, slab: UInt32)? {
        let start = UInt64(UInt(bitPattern: arena.memory))
        guard item >= start, item < start + UInt64(arena.pages) * 4096,
              let (zone, head) = table.slab(holding: table.frame(table.physical(item))) else { return nil }
        return (zone, head)
    }
    func base(of slab: UInt32) -> UInt64 { table.virtual(table.address(slab)) }
    func slabWord(_ slab: UInt32) -> UInt64 { table.owner(slab) }
    func setSlabWord(_ slab: UInt32, _ to: UInt64) { table.setOwner(slab, to) }
    func next(_ slab: UInt32) -> UInt32 { table.next(slab) }
    func setNext(_ slab: UInt32, _ to: UInt32) { table.setNext(slab, to) }
    func previous(_ slab: UInt32) -> UInt32 { table.previous(slab) }
    func setPrevious(_ slab: UInt32, _ to: UInt32) { table.setPrevious(slab, to) }
    func nextFree(_ item: UInt64) -> UInt32 { pointer(item).load(as: UInt32.self) }
    func setNextFree(_ item: UInt64, _ index: UInt32) { pointer(item).storeBytes(of: index, as: UInt32.self) }
    func write(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) { ItemFill.write(pointer(item), range, pattern) }
    func isWritten(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) -> Bool {
        ItemFill.isWritten(pointer(item), range, pattern)
    }
    func cache(_ cpu: Int, _ zone: UInt32) -> UnsafeMutablePointer<CpuCache<ZoneWorld>>? {
        guard cpu < cpus else { return nil }
        let key = cpu * 1000 + Int(zone)
        if let cache = caches[key] { return cache }
        let cache = UnsafeMutablePointer<CpuCache<ZoneWorld>>.allocate(capacity: 1)
        cache.initialize(to: CpuCache(world))
        caches[key] = cache
        return cache
    }
    var cachedCpus: Int { cpus }
    func isRefused() -> Bool {
        if refusals == 0 { return false }
        refusals -= 1
        return true
    }
    func fault(_ fault: ZoneFault, _ item: UInt64, _ zone: StaticString, _ id: UInt32) { faults.append(fault) }
}

/// So that a failure comes again.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ state >> 31) &* 0x9e37_79b9_7f4a_7c15
    }
}

@Suite struct ZoneTests {
    @Test func slabs() {
        func shape(_ size: Int, _ alignment: Int = 1) -> [Int] {
            guard let shape = SlabShape(size: size, alignment: alignment) else { return [] }
            return [shape.stride, Int(shape.order), Int(shape.items), shape.magazineCapacity]
        }
        #expect(shape(1) == [4, 0, 1024, 62])
        #expect(shape(16, 16) == [16, 0, 256, 62])
        #expect(shape(200, 64) == [256, 0, 16, 62])
        // Eight in 32 KiB would be needed, and no block up to that has them: one in the smallest.
        #expect(shape(3072, 1024) == [3072, 2, 5, 10] || shape(3072, 1024) == [3072, 3, 10, 10])
        #expect(shape(4096, 4096) == [4096, 0, 1, 8])
        #expect(shape(6000) == [6000, 1, 1, 5])
        #expect(shape(8192) == [8192, 1, 1, 4])
        #expect(shape(8193) == [8196, 2, 1, 0])
        #expect(shape(16 << 20) == [16 << 20, 12, 1, 0])
        #expect(shape(0) == [] && shape((16 << 20) + 1) == [] && shape(8, 3) == [] && shape(8, 32 << 20) == [])
        for size in 1..<4096 {
            let found = SlabShape(size: size, alignment: 1)!
            let block = 4096 << Int(found.order)
            #expect(found.stride >= size && Int(found.items) * found.stride <= block && found.items >= 1)
            if found.order <= 3 && found.items >= 8 { #expect(block - Int(found.items) * found.stride <= block / 8) }
        }
    }

    @Test func generalZones() {
        #expect(GeneralZones.index(size: 1, alignment: 1) == 0)
        #expect(GeneralZones.size(GeneralZones.index(size: 40, alignment: 8)!) == 48)
        #expect(GeneralZones.size(GeneralZones.index(size: 40, alignment: 32)!) == 64)
        #expect(GeneralZones.size(GeneralZones.index(size: 3072, alignment: 2048)!) == 4096)
        #expect(GeneralZones.index(size: 65537, alignment: 1) == nil && GeneralZones.index(size: 1, alignment: 1 << 17) == nil)
        #expect(GeneralZones.index(size: 0, alignment: 1) == nil)
        for index in 0..<GeneralZones.count {
            #expect(GeneralZones.size(index) % GeneralZones.alignment(index) == 0)
        }
    }

    /// No item is handed out twice, contents stay, and every count agrees.
    @Test(arguments: [(16, 3000), (200, 700), (1536, 200), (4096, 100), (16384, 30)], [true, false])
    func randomAllocationAndFreeing(_ kind: (size: Int, most: Int), _ checks: Bool) {
        let machine = ZoneMachine()
        let zone = machine.add(size: kind.size, checks: checks)
        var numbers = Numbers(state: UInt64(kind.size))
        var held: [UInt64: UInt64] = [:]
        var order: [UInt64] = []
        var isFilling = true
        for step in 0..<40_000 {
            machine.world.state.cpu = Int.random(in: 0..<3, using: &numbers)  // the third has no caches
            if held.count >= kind.most { isFilling = false }
            if held.isEmpty { isFilling = true }
            if Int.random(in: 0..<4, using: &numbers) < (isFilling ? 3 : 1) {
                let item = machine.allocate(zone)
                #expect(item != 0 && held[item] == nil)
                if item == 0 { break }
                UnsafeMutableRawPointer(bitPattern: UInt(item))!.storeBytes(of: UInt64(step), as: UInt64.self)
                held[item] = UInt64(step)
                order.append(item)
            } else if !order.isEmpty {
                let item = order.remove(at: Int.random(in: order.indices, using: &numbers))
                let value = UnsafeRawPointer(bitPattern: UInt(item))!.load(as: UInt64.self)
                #expect(value == held.removeValue(forKey: item))
                machine.free(zone, item)
            }
            if step % 4000 == 0 { machine.check() }
        }
        for item in order { machine.free(zone, item) }
        machine.check()
        #expect(machine.faults.isEmpty)
        let counts = machine.counts(zone)
        #expect(counts.allocations == counts.frees && counts.failures == 0 && counts.used == counts.cached)
        // The zone keeps two full magazines for each CPU, and each CPU two.
        #expect(counts.cached <= UInt64(2 * machine.cpus + 2 * machine.cpus) * UInt64(machine.shape(zone).magazineCapacity))
        // Without magazines, only two empty slabs stay.
        if machine.shape(zone).magazineCapacity == 0 { #expect(counts.slabs == 2) }
    }

    @Test func magazinesAreSwappedAndExchanged() {
        let machine = ZoneMachine()
        let zone = machine.add(size: 64)
        let items = (0..<1000).map { _ in machine.allocate(zone) }
        for item in items { machine.free(zone, item) }
        machine.check()
        let slabs = machine.counts(zone).slabs
        // Two magazines on the CPU, and as many full ones as two CPUs allow.
        #expect(machine.counts(zone).cached <= 6 * 62 && machine.counts(zone).cached > 4 * 62)
        // What is cached comes back without a new slab.
        let again = (0..<300).map { _ in machine.allocate(zone) }
        #expect(machine.counts(zone).slabs == slabs && Set(again).count == 300)
        for item in again { machine.free(zone, item) }
        machine.check()
    }

    @Test func withoutMemoryForAMagazineTheItemGoesToItsSlab() {
        let machine = ZoneMachine()
        machine.isOutOfMagazines = true
        let zone = machine.add(size: 64)
        let items = (0..<200).map { _ in machine.allocate(zone) }
        for item in items { machine.free(zone, item) }
        machine.check()
        #expect(machine.counts(zone).used == 0 && machine.counts(zone).cached == 0 && machine.counts(zone).slabs == 2)
        #expect(machine.faults.isEmpty)
    }

    @Test func noMemoryIsNil() {
        let machine = ZoneMachine(pages: 8)
        let zone = machine.add(size: 4096)
        var items: [UInt64] = []
        while case let item = machine.allocate(zone), item != 0 { items.append(item) }
        #expect(items.count == 8 && machine.counts(zone).failures == 1)
        machine.refusals = 1
        #expect(machine.allocate(zone) == 0 && machine.counts(zone).failures == 2)
        // The magazines' zone has no frame either, until the third slab is given back.
        for item in items { machine.free(zone, item) }
        machine.check()
        let counts = machine.counts(zone)
        #expect(counts.used == counts.cached && counts.cached > 0 && counts.cached < 8 && machine.faults.isEmpty)
        machine.world.state.cpu = 7
        machine.refusals = 1
        #expect(machine.allocate(zone) == 0 && machine.counts(zone).failures == 3)
    }

    @Test func theDebugChecksFindMistakes() {
        let machine = ZoneMachine()
        let zone = machine.add(size: 100, alignment: 4)
        let other = machine.add(size: 100, alignment: 4)
        let bytes = { (item: UInt64) in UnsafeMutableRawPointer(bitPattern: UInt(item))! }

        let first = machine.allocate(zone)
        machine.free(zone, first)
        machine.free(zone, first)
        #expect(machine.faults == [.freedTwice])
        machine.faults = []

        // Written while free.
        bytes(first).storeBytes(of: 1, toByteOffset: 50, as: UInt8.self)
        #expect(machine.allocate(zone) == first && machine.faults == [.usedAfterFree])

        machine.faults = []
        machine.free(other, first)
        machine.free(zone, first + 4)
        machine.free(zone, 8)
        #expect(machine.faults == [.notOfZone, .notOfZone, .notOfZone])

        // Beyond the size that was asked for, in the last byte of the stride.
        machine.faults = []
        let rounded = machine.add(size: 99, alignment: 4)
        let second = machine.allocate(rounded)
        bytes(second).storeBytes(of: 0, toByteOffset: 99, as: UInt8.self)
        machine.free(rounded, second)
        #expect(machine.faults == [.overrun])
    }

    @Test func schedules() {
        let schedule = FailureSchedule()
        /// The places of those that are refused. `#expect` cannot hold a noncopyable value.
        func refused(of count: Int) -> [Int] {
            var places: [Int] = []
            for place in 0..<count where schedule.refuses() { places.append(place) }
            return places
        }
        let none = refused(of: 9)
        schedule.start(3, every: false)
        let once = refused(of: 9), onceCounted = schedule.refused
        schedule.start(3, every: true)
        let every = refused(of: 9), everyCounted = schedule.refused
        schedule.start(0, every: false)
        let stopped = refused(of: 9), stoppedCounted = schedule.refused
        #expect(none == [] && once == [2] && every == [2, 5, 8] && stopped == [])
        #expect(onceCounted == 1 && everyCounted == 3 && stoppedCounted == 0)
    }
}
