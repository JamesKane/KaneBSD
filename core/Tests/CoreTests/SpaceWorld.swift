// SPDX-License-Identifier: BSD-2-Clause
import Arch
@testable import Core
import KernelFoundation

// Address spaces in the host's world, with tables that are a dictionary. The tables of the
// real ISAs are tried in SpaceTests.swift. There is one thread, so no CPU remembers anything.

/// What a `HostWorld` has of address spaces.
final class HostSpaces {
    var cores: [UInt64: UnsafeMutablePointer<SpaceCore<HostWorld>>] = [:]
    var tables: [UInt64: HostSpaceTables] = [:]
    var references: [UInt64: Int] = [:]
    var records: [UInt64: [UInt64]] = [:]
    private var last: UInt64 = 0
    fileprivate var lastRecord: UInt64 = 0
    /// How often a fault may wait for memory before it gives up.
    var patience = 0
}

final class HostSpaceTables {
    var entries: [UInt64: SpaceEntry] = [:]
    var places: Set<UInt64> = []
}

struct HostEntryTables: EntryTables, ~Copyable {
    let tables: HostSpaceTables
    let objects: HostObjects
    var root: Address<Physical> { Address(0x1000) }
    var pageLimit: UInt64 { 1 << 36 }

    func makePlace(_ page: UInt64) throws(Errno) {
        if tables.places.contains(page >> 9) { return }
        if objects.isRefused() { throw .ENOMEM }
        tables.places.insert(page >> 9)
    }
    func entry(_ page: UInt64) -> SpaceEntry { tables.entries[page] ?? .none }
    private func set(_ page: UInt64, _ entry: SpaceEntry?) {
        precondition(tables.places.contains(page >> 9), "an entry without a table")
        tables.entries[page] = entry
    }
    func map(_ page: UInt64, _ frame: UInt32, _ protection: Protection, _ type: MemoryType) throws(Errno) {
        set(page, .page(frame, protection, type))
    }
    func keep(_ page: UInt64, _ frame: UInt32) { set(page, .kept(frame)) }
    func clear(_ page: UInt64) { set(page, nil) }
    func next(_ page: UInt64, before end: UInt64) -> UInt64? {
        tables.entries.keys.filter { $0 >= page && $0 < end }.min()
    }
    func firstPlace(_ page: UInt64, before end: UInt64) -> UInt64 {
        next(page, before: end) ?? end
    }
    func freeSome() -> Bool { true }
}

extension HostWorld: SpaceWorld {
    typealias Tables = HostEntryTables

    func makeSpace() -> SpaceRef {
        let number = UInt64(spaces.cores.count + 1) * 0x100
        let tables = HostSpaceTables()
        let place = UnsafeMutablePointer<SpaceCore<HostWorld>>.allocate(capacity: 1)
        place.initialize(to: SpaceCore(self, HostEntryTables(tables: tables, objects: objects)))
        spaces.cores[number] = place
        spaces.tables[number] = tables
        spaces.references[number] = 1
        return SpaceRef(number)
    }

    subscript(space space: SpaceRef) -> SpaceCore<HostWorld> {
        @_unsafeSelfDependentResult borrow { spaces.cores[space.rawValue]!.pointee }
    }
    func refer(to space: SpaceRef) { spaces.references[space.rawValue]! += 1 }
    func release(_ space: SpaceRef) { spaces.references[space.rawValue]! -= 1 }

    func takeRecord() -> UInt64 {
        if objects.isRefused() { return 0 }
        var record: UInt64 = 32
        while spaces.records[record] != nil { record += 32 }
        spaces.records[record] = [.max, .max, .max, .max]
        return record
    }
    func giveRecord(_ record: UInt64) { precondition(spaces.records.removeValue(forKey: record) != nil) }
    func load(record: UInt64, _ word: Int) -> UInt64 { spaces.records[record]![word] }
    func store(record: UInt64, _ word: Int, _ value: UInt64) { spaces.records[record]![word] = value }

    func withMappingList<C: Context & ~Copyable, R>(
        _ frame: UInt32, _ context: inout C, _ body: (inout Spinning) -> R
    ) -> R {
        var spinning = Spinning()
        return body(&spinning)
    }
    func mappings(_ frame: UInt32) -> (first: UInt64, last: UInt64) {
        (objects.frames[frame]!.first, objects.frames[frame]!.last)
    }
    func setMappings(_ frame: UInt32, first: UInt64, last: UInt64) {
        objects.frames[frame]!.first = first
        objects.frames[frame]!.last = last
    }
    func holds(_ frame: UInt32) -> UInt32 { UInt32(objects.frames[frame]!.holds) }
    func addHold(_ frame: UInt32) {
        precondition(objects.frames[frame]!.state != .left, "a frame that has left gets a hold")
        objects.frames[frame]!.holds += 1
    }
    func dropHold(_ frame: UInt32) -> Bool {
        precondition(objects.frames[frame]!.holds > 0)
        objects.frames[frame]!.holds -= 1
        return objects.frames[frame]!.holds == 0 && objects.frames[frame]!.state == .left
    }
    func freeHeldFrame(_ frame: UInt32) {
        precondition(objects.frames[frame]!.first == 0, "a frame is freed while it is mapped")
        objects.frames[frame]!.state = .taken
        freeFrame(frame)
    }
    func prepareMapping(_ frame: UInt32, _ protection: Protection) {
        let was = objects.frames[frame]!.isFetchable
        objects.frames[frame]!.isFetchable = !protection.contains(.write) && (was || protection.contains(.execute))
    }

    func loadUserRoot(_ root: Address<Physical>) {}
    func loadKernelRoot() {}
    func invalidateHere(userPage page: UInt64) {}
    func shootDown(_ first: UInt64, pages: UInt64, of space: SpaceRef, _ context: inout Sleepable) {}
    func shootDownAll(_ context: inout Sleepable) {}

    // `MemoryWorld`, of which a space asks nothing more.
    func invalidateHere(_ range: PageRange) {}
    func invalidateHere() {}
    var remoteInvalidation: RemoteInvalidation { .direct }
    func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {}
    func invalidateUserHere(_ start: UInt64, pages: Int) {}
    func invalidateUserOthers(_ start: UInt64, pages: Int, _ cpus: CpuSet) {}
    func hasUserRoot(_ root: UInt64) -> Bool { false }
    func load(_ magazine: Magazine, _ word: Int) -> UInt64 { 0 }
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) {}
}

extension HostWorld: FaultWorld {
    func forgetFetchable(_ frame: UInt32) { objects.frames[frame]!.isFetchable = false }
    func write(_ bytes: RawSpan, toFrame frame: UInt32, at offset: Int) {
        // A frame is one word here, its first.
        precondition(offset == 0 && bytes.byteCount == 8)
        objects.frames[frame]!.contents = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
    }
    func waitForMemory(_ waits: inout UInt64, _ context: inout Sleepable) -> Bool {
        waits += 1
        return waits <= spaces.patience
    }
}

/// An address space in the host's world.
final class HostSpace: ProgramSpace {
    let world: HostWorld
    let tables: SpaceRef
    var map: ProgramMap<HostWorld>

    init(_ world: HostWorld, _ map: consuming ProgramMap<HostWorld>) {
        self.world = world
        tables = world.makeSpace()
        self.map = map
    }

    func withShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing ProgramMap<HostWorld>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        try body(map, &context)
    }
    func withExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout ProgramMap<HostWorld>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        try body(&map, &context)
    }
}
