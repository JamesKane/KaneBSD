// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import KernelFoundation
import Synchronization

// The kernel's zones: the table of them, what they need of frames and of the CPU,
// `memory_allocate`, and steps 4 to 7 of "From boot to zones" (docs/lld/kernel-memory.md).

#if KANE_DEBUG
private let checks = true
#else
private let checks = false
#endif

private var zoneLimit: Int { 256 }
private var magazineZone: UInt32 { UInt32(GeneralZones.count) }

/// The zones, in memory of their own, so that nothing that points to one can move.
@safe private struct ZoneTable: ~Copyable {
    private let cores: UnsafeMutablePointer<ZoneCore<KernelWorld>>
    let count: Atomic<Int>

    /// `memory` has room for `zoneLimit` zones, and `made` are in it.
    @unsafe init(_ memory: UnsafeMutablePointer<ZoneCore<KernelWorld>>, made: Int) {
        // Sound: the caller's memory, which is never freed.
        unsafe cores = memory
        count = Atomic(made)
    }

    subscript(_ id: UInt32) -> UnsafeMutablePointer<ZoneCore<KernelWorld>> {
        precondition(id < zoneLimit)
        // Sound: inside the table. Whoever has an id got it after the zone was made.
        return unsafe cores + Int(id)
    }
}

/// Started when the general zones are made.
private let zones = Late<ZoneTable>()
private let schedule = FailureSchedule()
private let cachedCpuCount = Atomic<Int>(0)
/// For each CPU, the address of its caches of all zones, or 0. Written before it starts.
nonisolated(unsafe) private var cpuCaches = InlineArray<256, UInt64>(repeating: 0)

private func pointer(_ address: UInt64) -> UnsafeMutableRawPointer {
    // Sound: only of addresses that the frames' table or a zone gave, which are not null.
    unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))!
}

func isAllocationRefused() -> Bool {
    #if KANE_DEBUG
    schedule.refuses()
    #else
    false
    #endif
}

/// Makes the n-th allocation from now on fail, or each n-th. 0 stops it. Only a debug
/// build does it.
public func failAllocations(_ number: UInt64, every: Bool = false) { schedule.start(number, every: every) }

/// The same as `debug.kane.fail_allocation` says: `n`, or `every:n`.
public func failAllocations(asSetIn loader: borrowing LoaderMetadata) {
    if let number = loader.number(of: "debug.kane.fail_allocation") { failAllocations(number) }
    if let number = loader.number(of: "debug.kane.fail_allocation", after: "every:") {
        failAllocations(number, every: true)
    }
}

/// How many the schedule has refused since it started.
public func refusedAllocations() -> UInt64 { schedule.refused }

private struct KernelZones: ZoneStore {
    typealias World = KernelWorld

    func makeSlab(_ zone: UInt32, _ shape: SlabShape) -> UInt32? {
        do throws(Errno) {
            let first = try allocateFrames(order: shape.order, .slab).leak()
            let table = frameTable
            table.makeSlab(table.frame(first), order: shape.order, zone: zone)
            return table.frame(first)
        } catch {
            return nil
        }
    }

    func endSlab(_ slab: UInt32, _ zone: UInt32, _ shape: SlabShape) {
        let table = frameTable
        table.endSlab(slab, order: shape.order, zone: zone)
        // Sound: `makeSlab` leaked this block, and nothing is left in it. Dropped, so given back.
        _ = unsafe FrameBlock(adopting: table.address(slab), order: shape.order)
    }

    func makeMagazine() -> Magazine? {
        // Sound: the magazines' zone is made before the table is started.
        let item = unsafe zones.value[magazineZone].pointee.allocate(KernelWorld(), self, asked: 512)
        return item == 0 ? nil : Magazine(item)
    }

    func holder(of item: UInt64) -> (zone: UInt32, slab: UInt32)? {
        let table = frameTable
        let physical = table.physical(item)
        guard physical >= table.base, physical.rawValue - table.base.rawValue < 1 << 44,
              let (zone, head) = table.slab(holding: table.frame(physical)) else { return nil }
        return (zone, head)
    }

    func base(of slab: UInt32) -> UInt64 { frameTable.virtual(frameTable.address(slab)) }
    func slabWord(_ slab: UInt32) -> UInt64 { frameTable.owner(slab) }
    func setSlabWord(_ slab: UInt32, _ to: UInt64) { frameTable.setOwner(slab, to) }
    func next(_ slab: UInt32) -> UInt32 { frameTable.next(slab) }
    func setNext(_ slab: UInt32, _ to: UInt32) { frameTable.setNext(slab, to) }
    func previous(_ slab: UInt32) -> UInt32 { frameTable.previous(slab) }
    func setPrevious(_ slab: UInt32, _ to: UInt32) { frameTable.setPrevious(slab, to) }

    func nextFree(_ item: UInt64) -> UInt32 {
        // Sound: a free item of a slab, at least 4 bytes and aligned to them.
        unsafe pointer(item).load(as: UInt32.self)
    }
    func setNextFree(_ item: UInt64, _ index: UInt32) {
        // Sound: the same.
        unsafe pointer(item).storeBytes(of: index, as: UInt32.self)
    }

    func write(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) {
        // Sound: the zone asks only for offsets inside the item.
        unsafe ItemFill.write(pointer(item), range, pattern)
    }
    func isWritten(_ item: UInt64, _ range: Range<Int>, _ pattern: UInt32) -> Bool {
        // Sound: the same.
        unsafe ItemFill.isWritten(pointer(item), range, pattern)
    }

    func cache(_ cpu: Int, _ zone: UInt32) -> UnsafeMutablePointer<CpuCache<KernelWorld>>? {
        // Sound: 0, or the `zoneLimit` caches that `startCpuCaches` made, which stay.
        guard let first = unsafe UnsafeMutablePointer<CpuCache<KernelWorld>>(bitPattern: UInt(cpuCaches[cpu])) else { return nil }
        // Sound: inside them.
        return unsafe first + Int(zone)
    }

    var cachedCpus: Int { cachedCpuCount.load(ordering: .relaxed) }
    func isRefused() -> Bool { isAllocationRefused() }

    func fault(_ fault: ZoneFault, _ item: UInt64, _ zone: StaticString, _ id: UInt32) {
        let what: StaticString = switch fault {
        case .notOfZone: "is not an item of this zone"
        case .freedTwice: "was freed twice"
        case .overrun: "was written beyond the size that was asked for"
        case .usedAfterFree: "was written while it was free"
        }
        // Sound: the faulting zone is made.
        let size = unsafe zones.value[id].pointee.size
        if let (holder, _) = holder(of: item) {
            // Sound: a slab's zone is made.
            let found = unsafe zones.value[holder].pointee.size
            panic("zone \(zone) of \(size): \(hex: item) \(what); its slab is of \(found)")
        }
        panic("zone \(zone) of \(size): \(hex: item) \(what); it is in no slab")
    }
}

/// Items of one size: a handle, which is an index into the table. A zone never ends.
public struct Zone: Sendable {
    private let id: UInt32

    private init(id: UInt32) { self.id = id }

    /// `EINVAL` when no block of frames holds such an item. `ENOSPC` when there are too
    /// many zones. Not before `startAllocator`.
    public init(name: StaticString, size: Int, alignment: Int) throws(Errno) {
        guard let shape = SlabShape(size: size, alignment: alignment) else { throw .EINVAL }
        var id = zones.value.count.load(ordering: .relaxed)
        while true {
            guard id < zoneLimit else { throw .ENOSPC }
            // Relaxed: the number only divides the table.
            let (isTaken, found) = zones.value.count.compareExchange(expected: id, desired: id + 1, ordering: .relaxed)
            if isTaken { break }
            id = found
        }
        // Sound: the place is this caller's, and nobody has its id yet.
        unsafe zones.value[UInt32(id)].initialize(to: ZoneCore(
            KernelWorld(), name: name, id: UInt32(id), shape: shape, size: size,
            capacity: shape.magazineCapacity, checks: checks))
        self.id = UInt32(id)
    }

    /// Nil when there is no memory. Never waits. The same code may call it as `memory_allocate`.
    @unsafe public func allocate() -> UnsafeMutableRawPointer? {
        // Sound: a handle's zone is made, and stays.
        let size = unsafe zones.value[id].pointee.size
        // Sound: the same.
        let item = unsafe zones.value[id].pointee.allocate(KernelWorld(), KernelZones(), asked: size)
        return item == 0 ? nil : unsafe pointer(item)
    }

    /// `item` came from `allocate` of this zone, and is not used again.
    @unsafe public func free(_ item: UnsafeMutableRawPointer) {
        // Sound: as in `allocate`.
        let size = unsafe zones.value[id].pointee.size
        // Sound: the same.
        unsafe zones.value[id].pointee.free(KernelWorld(), KernelZones(), UInt64(UInt(bitPattern: item)), asked: size)
    }

    public var name: StaticString {
        // Sound: as in `allocate`.
        unsafe zones.value[id].pointee.name
    }

    /// Exact only while nobody uses the zone.
    public func counts() -> ZoneCounts {
        // Sound: as in `allocate`.
        unsafe zones.value[id].pointee.counts(KernelWorld(), KernelZones())
    }
}

/// What every zone has done and holds, and the frames that its slabs have. Exact only
/// while nobody allocates.
public func forEachZone(_ body: (StaticString, ZoneCounts, _ frames: UInt64) -> Void) {
    for id in 0..<UInt32(zones.value.count.load(ordering: .relaxed)) {
        // Sound: a zone below the count is made, since nobody is making one.
        let counts = unsafe zones.value[id].pointee.counts(KernelWorld(), KernelZones())
        // Sound: the same.
        unsafe body(zones.value[id].pointee.name, counts, counts.slabs << UInt64(zones.value[id].pointee.shape.order))
    }
}

/// The same without any lock, for the debugger, with each zone's size. Nothing before the
/// zones have started.
func forEachZoneWithoutLocks(_ body: (StaticString, Int, ZoneCounts) -> Void) {
    guard zones.isStarted else { return }
    for id in 0..<UInt32(zones.value.count.load(ordering: .relaxed)) {
        // Sound: a zone below the count is made. A CPU that was stopped while it made one
        // leaves numbers of nothing, which are only shown.
        unsafe body(zones.value[id].pointee.name, zones.value[id].pointee.size,
                    zones.value[id].pointee.countsWithoutLock(KernelWorld(), KernelZones()))
    }
}

/// Like `allocate`, and tries again until there is memory. Nothing reclaims any in M1, so
/// this can be for ever.
@unsafe public func allocateWaiting(_ zone: Zone, _ context: inout Sleepable) -> UnsafeMutableRawPointer {
    var tries: UInt64 = 0
    while true {
        // Sound: the caller takes over what `allocate` asks of it.
        if let item = unsafe zone.allocate() { return unsafe item }
        // 10 ms. Before there are threads this spins, and the times are not real ones.
        if threadsAreRunning() {
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
        } else {
            for _ in 0..<100_000 { processor_pause() }
        }
        tries &+= 1
        if tries == 1000 { log("zone \(zone.name): waiting for memory for 10 s") }
    }
}

/// Serves `memory_allocate` until there are zones. What it gave out is never freed.
nonisolated(unsafe) private var area = InlineArray<2048, UInt64>(repeating: 0)
private let areaUsed = Atomic<Int>(0)

private var areaStart: UInt64 {
    // Sound: only the address of a global, which stays.
    withUnsafeMutablePointer(to: &area) { UInt64(UInt(bitPattern: $0)) }
}

private func allocateFromArea(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    guard alignment <= 16, size <= 2048 * 8 else { return nil }
    let taken = (size + 15) & ~15
    // Relaxed: the number only divides the area. Whoever shares the memory orders its contents.
    let end = areaUsed.wrappingAdd(taken, ordering: .relaxed).newValue
    guard end <= 2047 * 8 else { return nil }
    // Sound: inside `area`, and no other caller gets this part of it.
    return unsafe pointer(((areaStart + 15) & ~15) + UInt64(end - taken))
}

@c @implementation
public func memory_allocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    guard size > 0, alignment > 0 else { return nil }
    // Sound: what it returns is the caller's, as from any other path here.
    guard zones.isStarted else { return unsafe allocateFromArea(size, alignment) }
    guard let index = GeneralZones.index(size: size, alignment: alignment) else {
        #if KANE_DEBUG
        panic("memory_allocate of \(size) bytes aligned to \(alignment): ask for a mapping")
        #else
        return nil
        #endif
    }
    // Sound: the general zones are made before the table is started.
    let item = unsafe zones.value[UInt32(index)].pointee.allocate(KernelWorld(), KernelZones(), asked: size)
    return item == 0 ? nil : unsafe pointer(item)
}

@c @implementation
public func memory_free(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    let address = UInt64(UInt(bitPattern: memory))
    if address >= areaStart, address < areaStart + 2048 * 8 { return }
    guard let index = GeneralZones.index(size: size, alignment: alignment) else {
        panic("memory_free of \(hex: address) with size \(size) and alignment \(alignment), which nothing has")
    }
    // Sound: as in `memory_allocate`. The zone compares the address with the frame's record.
    unsafe zones.value[UInt32(index)].pointee.free(KernelWorld(), KernelZones(), address, asked: size)
}

private func order(holding bytes: Int) -> UInt8 {
    var order: UInt8 = 0
    while 4096 << Int(order) < bytes { order += 1 }
    return order
}

/// Memory for the allocator itself, at boot, which is never given back.
private func bootBlock(_ bytes: Int, _ use: FrameUse) -> UInt64 {
    do throws(Errno) {
        let first = try allocateFrames(order: order(holding: bytes), use).leak()
        return frameTable.virtual(first)
    } catch {
        panic("no memory for the zones: \(bytes) bytes, \(error)")
    }
}

/// Step 6.
private func startZones() {
    let stride = MemoryLayout<ZoneCore<KernelWorld>>.stride
    let memory = bootBlock(zoneLimit * stride, .slab)
    // Sound: a new block with room for `zoneLimit` zones, aligned to a page.
    let cores = unsafe pointer(memory).bindMemory(to: ZoneCore<KernelWorld>.self, capacity: zoneLimit)
    let world = KernelWorld()
    for index in 0..<GeneralZones.count {
        let size = GeneralZones.size(index)
        let shape = SlabShape(size: size, alignment: GeneralZones.alignment(index))!
        // Sound: inside the block.
        unsafe (cores + index).initialize(to: ZoneCore(
            world, name: "memory", id: UInt32(index), shape: shape, size: size, capacity: shape.magazineCapacity,
            checks: checks))
    }
    // No CPU caches: its items are what the caches are made of.
    // Sound: the same.
    unsafe (cores + Int(magazineZone)).initialize(to: ZoneCore(
        world, name: "magazines", id: magazineZone, shape: SlabShape(size: 512, alignment: 512)!, size: 512,
        capacity: 0, checks: false, rank: .magazineZone))
    // Sound: the block, which stays, with these zones made.
    let table = unsafe ZoneTable(cores, made: GeneralZones.count + 1)
    do throws(Errno) { try zones.start(table) } catch { panic("zones: \(error)") }
}

/// Step 7, for CPU 0, and for each other CPU before it is asked to start. A CPU without
/// caches goes to the zones directly.
public func startCpuCaches(of cpu: Int) throws(Errno) {
    precondition(cpu >= 0 && cpu < CpuSet.capacity && cpuCaches[cpu] == 0)
    let frames = (MemoryLayout<FrameCache>.stride + 15) & ~15
    let bytes = frames + zoneLimit * MemoryLayout<CpuCache<KernelWorld>>.stride
    let first = try allocateFrames(order: order(holding: bytes), .cpuArea).leak()
    let memory = frameTable.virtual(first)
    // Sound: a new block with room for both, aligned to a page.
    let caches = unsafe pointer(memory + UInt64(frames)).bindMemory(to: CpuCache<KernelWorld>.self, capacity: zoneLimit)
    for zone in 0..<zoneLimit {
        // Sound: inside the block.
        unsafe (caches + zone).initialize(to: CpuCache(KernelWorld()))
    }
    // Sound: the block's start, which stays, and only this CPU will use.
    unsafe startFrameCache(of: cpu, at: pointer(memory).bindMemory(to: FrameCache.self, capacity: 1))
    cpuCaches[cpu] = UInt64(UInt(bitPattern: caches))
    cachedCpuCount.wrappingAdd(1, ordering: .relaxed)
}

/// Steps 4 to 7, once, by the one CPU that runs. `runs` is what is left of `BootMemory`'s
/// list, after what was taken for the tables and the records.
///
/// The record of frame n, counted from `base`, is at `records + FrameTable.recordSize * n`, and those of each
/// aligned 16 MiB block that has any of `runs` in it must be mapped, with contents that do
/// not matter. A physical address plus `offset` must show the RAM. In the final kernel they
/// are `AddressMap.kernel.frameRecords.start` and what `directMapped` adds.
@unsafe public func startAllocator(_ runs: borrowing MemoryRuns, base: Address<Physical>, records: UInt64, offset: UInt64) {
    // Sound: the caller's promise.
    startFrames(unsafe FrameTable(records: records, base: base, offset: offset), runs)
    startZones()
    do throws(Errno) { try startCpuCaches(of: 0) } catch { panic("caches of CPU 0: \(error)") }
}
