// SPDX-License-Identifier: BSD-2-Clause
// The kernel's page tables of a space and lists of mappings, with the real tables of all
// three ISAs, against a plain model, on one thread that plays every CPU.
import Arch
@testable import Core
import KernelFoundation
import Maps
import Testing

/// Not the address of anything: only its pages' entries are written.
private let frameBase: UInt64 = 0x4000_0000

private final class Box {
    var value: UInt64
    init(_ value: UInt64) { self.value = value }
}

private struct Frame {
    var first: UInt64 = 0, last: UInt64 = 0
    var holds: UInt32 = 0
    var isLeft = false
    var isFree = false
    var isFetchable = false
}

private struct Place: Hashable {
    let space: Int
    let page: UInt64
}

private final class Machine {
    var frames: [UInt32: Frame] = [:]
    var records: [UInt64: [UInt64]] = [:]
    var tables: Set<UInt64> = []
    var spaces: [UInt64: UnsafeMutableRawPointer] = [:]
    var references: [UInt64: Int] = [:]
    /// What the CPUs may still remember of each page: frames.
    var remembered: [Place: Set<UInt32>] = [:]
    var shootDowns = 0
    var everything = 0
    var instructionSyncs = 0
    /// Of the allocations of records and tables, the one that fails, counted from here. 0: none.
    var failAt = 0
    var refused = 0
    /// Runs in the middle of a shoot-down of a space, once.
    var during: (() -> Void)?

    func isRefused() -> Bool {
        if failAt == 0 { return false }
        failAt -= 1
        if failAt != 0 { return false }
        refused += 1
        return true
    }
}

private struct HostMemory: ProgramTableMemory {
    let machine: Machine

    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot {
        precondition(machine.tables.contains(table.rawValue), "a table that was given back is used")
        return unsafe TableSlot(at: UnsafeMutableRawPointer(bitPattern: UInt(table.rawValue) + 8 * UInt(index))!)
    }
    func takeTable() throws(Errno) -> Address<Physical> {
        if machine.isRefused() { throw .ENOMEM }
        let table = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        table.initializeMemory(as: UInt8.self, repeating: 0, count: 4096)
        let address = UInt64(UInt(bitPattern: table))
        machine.tables.insert(address)
        return Address(address)
    }
    func giveTable(_ table: Address<Physical>) {
        precondition(machine.tables.remove(table.rawValue) != nil, "a table is given back twice")
        UnsafeMutableRawPointer(bitPattern: UInt(table.rawValue))!.deallocate()
    }
    func address(ofFrame frame: UInt32) -> Address<Physical> { Address(frameBase + UInt64(frame) * 4096) }
    func frame(at address: Address<Physical>) -> UInt32 { UInt32((address.rawValue - frameBase) / 4096) }
}

private struct SpaceTestWorld<Layout: PageTableLayout>: SpaceWorld {
    typealias Tables = LayoutTables<Layout, HostMemory>
    let machine: Machine

    struct Word: AtomicWord {
        let box: Box
        func load(_ order: LoadOrder) -> UInt64 { box.value }
        func store(_ value: UInt64, _ order: StoreOrder) { box.value = value }
        private func update(_ change: (UInt64) -> UInt64) -> UInt64 {
            let old = box.value
            box.value = change(old)
            return old
        }
        func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { update { _ in value } }
        func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 &+ value } }
        func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 &- value } }
        func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 | bits } }
        func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 & bits } }
        func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
            if box.value != expected { return false }
            box.value = value
            return true
        }
    }
    struct Plain: PlainWord {
        let box: Box
        func load() -> UInt64 { box.value }
        func store(_ value: UInt64) { box.value = value }
    }
    /// Its rank, and whether it is held.
    struct Lock {
        let rank: LockRank
        let held: Box
    }

    func makeWord(_ name: StaticString, _ value: UInt64) -> Word { Word(box: Box(value)) }
    func makePlain(_ name: StaticString, _ value: UInt64) -> Plain { Plain(box: Box(value)) }
    func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock { Lock(rank: rank, held: Box(0)) }
    func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        precondition(lock.held.value == 0, "a lock is taken twice")
        lock.held.value = 1
        defer { lock.held.value = 0 }
        var spinning = Spinning()
        return body(&spinning)
    }
    func masked<R>(_ body: (inout Masked) -> R) -> R { withInterruptsMasked { (masked: inout Masked) in body(&masked) } }
    func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R {
        var pinned = Pinned()
        return body(&pinned)
    }
    func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int { 0 }
    func cpuHint() -> Int { 0 }
    func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool) { precondition(isDone(word.box.value)) }
    func fence() {}
    func interrupt(_ cpu: Int, _ kind: InterCpu) {}
    func invalidateHere(_ range: PageRange) {}
    func invalidateHere() {}
    var remoteInvalidation: RemoteInvalidation { .direct }
    func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {}
    func invalidateUserHere(_ start: UInt64, pages: Int) {}
    func invalidateUserOthers(_ start: UInt64, pages: Int, _ cpus: CpuSet) {}
    func hasUserRoot(_ root: UInt64) -> Bool { true }
    func load(_ magazine: Magazine, _ word: Int) -> UInt64 { 0 }
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) {}

    private func pointer(_ space: SpaceRef) -> UnsafeMutablePointer<SpaceCore<Self>> {
        precondition((machine.references[space.rawValue] ?? 0) > 0, "a space that has gone is touched")
        return machine.spaces[space.rawValue]!.assumingMemoryBound(to: SpaceCore<Self>.self)
    }
    subscript(space space: SpaceRef) -> SpaceCore<Self> {
        @_unsafeSelfDependentResult borrow { pointer(space).pointee }
    }
    func refer(to space: SpaceRef) { machine.references[space.rawValue]! += 1 }
    func release(_ space: SpaceRef) { machine.references[space.rawValue]! -= 1 }

    func takeRecord() -> UInt64 {
        if machine.isRefused() { return 0 }
        var record: UInt64 = 32
        while machine.records[record] != nil { record += 32 }
        machine.records[record] = [.max, .max, .max, .max]
        return record
    }
    func giveRecord(_ record: UInt64) { precondition(machine.records.removeValue(forKey: record) != nil) }
    func load(record: UInt64, _ word: Int) -> UInt64 { machine.records[record]![word] }
    func store(record: UInt64, _ word: Int, _ value: UInt64) { machine.records[record]![word] = value }

    func withMappingList<C: Context & ~Copyable, R>(_ frame: UInt32, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        var spinning = Spinning()
        return body(&spinning)
    }
    private func live(_ frame: UInt32) -> Frame {
        precondition(!machine.frames[frame]!.isFree, "a free frame is used")
        return machine.frames[frame]!
    }
    func mappings(_ frame: UInt32) -> (first: UInt64, last: UInt64) { (live(frame).first, live(frame).last) }
    func setMappings(_ frame: UInt32, first: UInt64, last: UInt64) {
        machine.frames[frame]!.first = first
        machine.frames[frame]!.last = last
    }
    func holds(_ frame: UInt32) -> UInt32 { live(frame).holds }
    func addHold(_ frame: UInt32) {
        precondition(!live(frame).isLeft)
        machine.frames[frame]!.holds += 1
    }
    func dropHold(_ frame: UInt32) -> Bool {
        precondition(live(frame).holds > 0)
        machine.frames[frame]!.holds -= 1
        return machine.frames[frame]!.holds == 0 && machine.frames[frame]!.isLeft
    }
    func freeHeldFrame(_ frame: UInt32) {
        let found = live(frame)
        precondition(found.first == 0 && found.holds == 0, "a frame is freed while it is mapped or held")
        precondition(!machine.remembered.values.contains { $0.contains(frame) }, "a frame is freed that a CPU may use")
        machine.frames[frame]!.isFree = true
    }
    /// What the frame's object does.
    func leave(_ frame: UInt32) {
        precondition(live(frame).first == 0 && !live(frame).isLeft)
        if live(frame).holds == 0 { freeHeldFrame(frame) } else { machine.frames[frame]!.isLeft = true }
    }
    func prepareMapping(_ frame: UInt32, _ protection: Protection) {
        let was = live(frame).isFetchable
        if protection.contains(.execute) && !was { machine.instructionSyncs += 1 }
        machine.frames[frame]!.isFetchable = !protection.contains(.write) && (was || protection.contains(.execute))
    }

    func loadUserRoot(_ root: Address<Physical>) {}
    func loadKernelRoot() {}
    func invalidateHere(userPage page: UInt64) {}
    func shootDown(_ first: UInt64, pages: UInt64, of space: SpaceRef, _ context: inout Sleepable) {
        machine.shootDowns += 1
        if let during = machine.during {
            machine.during = nil
            during()
        }
        for place in machine.remembered.keys where place.space == Int(space.rawValue)
            && place.page >= first && place.page < first + pages {
            machine.remembered[place] = []
        }
    }
    func shootDownAll(_ context: inout Sleepable) {
        machine.everything += 1
        machine.remembered = [:]
    }
}

/// What a page of a space has in the model.
private struct Mapped: Equatable {
    var frame: UInt32
    var protection: Protection
}

private struct Random {
    var state: UInt64
    mutating func next(_ below: UInt64) -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state % below
    }
}

/// Pages in one table, at the end of it and the start of the next, and far away.
private let pages: [UInt64] = [0, 1, 2, 3, 5, 510, 511, 512, 513, 1024, 1 << 18, (1 << 18) + 1, 1 << 25, (1 << 25) + 700]
private let protections: [Protection] = [.read, Protection.read.union(.write), Protection.read.union(.execute), .all]

private final class Harness<Layout: PageTableLayout> {
    let machine = Machine()
    let world: SpaceTestWorld<Layout>
    let layout: Layout
    let kernelRoot: Address<Physical>
    var model: [Int: [UInt64: Mapped]] = [:]
    private var lastSpace = 0
    private var lastFrame: UInt32 = 0
    var liveFrames: [UInt32] = []

    init(_ layout: Layout) {
        self.layout = layout
        world = SpaceTestWorld(machine: machine)
        kernelRoot = try! HostMemory(machine: machine).takeTable()
        for index in layout.kernelRootSlots {
            HostMemory(machine: machine).slot(kernelRoot, index).set(PageTableEntry(bits: UInt64(index) << 12 | 1))
        }
    }

    deinit { HostMemory(machine: machine).giveTable(kernelRoot) }

    var spaces: [Int] { model.keys.sorted() }
    func ref(_ space: Int) -> SpaceRef { SpaceRef(UInt64(space)) }

    func makeSpace() throws(Errno) -> Int {
        let table = try LayoutTables(layout, HostMemory(machine: machine), kernelRoot: kernelRoot)
        let root = table.root
        lastSpace += 1
        let place = UnsafeMutablePointer<SpaceCore<SpaceTestWorld<Layout>>>.allocate(capacity: 1)
        place.initialize(to: SpaceCore(world, table))
        machine.spaces[UInt64(lastSpace)] = UnsafeMutableRawPointer(place)
        machine.references[UInt64(lastSpace)] = 1
        model[lastSpace] = [:]
        for index in layout.kernelRootSlots {
            #expect(HostMemory(machine: machine).slot(root, index).entry.bits == UInt64(index) << 12 | 1)
        }
        return lastSpace
    }

    func endSpace(_ space: Int) {
        var context = Sleepable()
        // Every thread has left it, and each CPU dropped what it had when it did.
        for place in machine.remembered.keys where place.space == space { machine.remembered[place] = [] }
        world.end(ref(space), &context)
        #expect(machine.references[UInt64(space)] == 1)
        let place = machine.spaces.removeValue(forKey: UInt64(space))!.assumingMemoryBound(to: SpaceCore<SpaceTestWorld<Layout>>.self)
        place.deinitialize(count: 1)
        place.deallocate()
        machine.references[UInt64(space)] = nil
        model[space] = nil
    }

    func makeFrame() -> UInt32 {
        lastFrame += 1
        machine.frames[lastFrame] = Frame()
        liveFrames.append(lastFrame)
        return lastFrame
    }

    func enter(_ space: Int, _ page: UInt64, _ frame: UInt32, _ protection: Protection, replacing: Bool) throws(Errno) {
        var context = Sleepable()
        let had = model[space]![page]
        let result = try world.enter(ref(space), page: page, frame: frame, protection, .normal, replacing: replacing, &context)
        if let had, had.frame == frame {
            if had.protection.contains(protection) {
                #expect(result == .already)
            } else {
                #expect(result == .entered)
                model[space]![page]!.protection = had.protection.union(protection)
            }
        } else if let had, !replacing {
            #expect(result == .occupied(had.frame))
        } else {
            #expect(result == .entered)
            model[space]![page] = Mapped(frame: frame, protection: protection)
        }
    }

    func remove(_ space: Int, _ page: UInt64, _ frame: UInt32) {
        var context = Sleepable()
        let before = machine.shootDowns
        world.remove(ref(space), page: page, frame: frame, &context)
        #expect(machine.shootDowns == before + 1)
        if model[space]![page]?.frame == frame { model[space]![page] = nil }
    }

    func clear(_ space: Int, _ span: PageSpan) {
        var context = Sleepable()
        let before = machine.shootDowns
        world.clear(ref(space), span, &context)
        #expect(machine.shootDowns == before + 1, "a range is shot down whether or not anything was found")
        for page in model[space]!.keys where span.contains(page) { model[space]![page] = nil }
    }

    func restrict(_ space: Int, _ span: PageSpan, to protection: Protection) {
        var context = Sleepable()
        world.restrict(ref(space), span, to: protection, &context)
        for (page, mapped) in model[space]! where span.contains(page) {
            if protection == .none {
                model[space]![page] = nil
            } else {
                model[space]![page]!.protection = mapped.protection.intersection(protection.union(.read))
            }
        }
    }

    func removeAll(_ frame: UInt32) {
        var context = Sleepable()
        world.removeAllMappings(frame, &context)
        for space in spaces {
            for (page, mapped) in model[space]! where mapped.frame == frame { model[space]![page] = nil }
        }
        #expect(!machine.remembered.values.contains { $0.contains(frame) })
    }

    /// The tables, the lists and what CPUs remember, against the model.
    func check() {
        var context = Sleepable()
        var mappings: [UInt32: [Place]] = [:]
        for space in spaces {
            for page in pages {
                let expected: SpaceEntry = model[space]![page].map { .page($0.frame, $0.protection, .normal) } ?? .none
                let found = world.entry(ref(space), page: page, &context)
                #expect(found == expected, "page \(page) of space \(space)")
                let place = Place(space: space, page: page)
                if case .page(let frame, _, _) = found {
                    #expect(machine.remembered[place, default: []].subtracting([frame]).isEmpty,
                            "a CPU may remember another frame where one is mapped")
                    machine.remembered[place] = [frame]
                    mappings[frame, default: []].append(place)
                }
            }
        }
        var total = 0
        for frame in liveFrames {
            let record = machine.frames[frame]!
            #expect(record.holds == 0 || record.isFree == false)
            var places: [Place] = []
            var at = record.first, previous: UInt64 = 0
            while at != 0 {
                let words = machine.records[at]!
                places.append(Place(space: Int(words[0]), page: words[1]))
                #expect(words[3] == previous)
                (previous, at) = (at, words[2])
            }
            #expect(record.last == previous && record.holds == 0)
            #expect(Set(places) == Set(mappings[frame] ?? []) && places.count == (mappings[frame] ?? []).count)
            total += places.count
        }
        #expect(machine.records.count == total, "a record is lost")
    }

    func endAll() {
        for space in spaces { endSpace(space) }
        for frame in liveFrames { world.leave(frame) }
        #expect(machine.records.isEmpty)
        #expect(machine.tables == [kernelRoot.rawValue])
        #expect(machine.frames.values.allSatisfy { $0.isFree })
    }
}

private func randomOperations<Layout: PageTableLayout>(_ layout: Layout, seed: UInt64, fails: Bool) throws {
    let harness = Harness(layout)
    var random = Random(state: seed)
    for _ in 0..<3 { _ = try harness.makeSpace() }
    for _ in 0..<5 { _ = harness.makeFrame() }
    var refusals = 0
    for _ in 0..<1500 {
        let spaces = harness.spaces
        let space = spaces[Int(random.next(UInt64(spaces.count)))]
        let page = pages[Int(random.next(UInt64(pages.count)))]
        let frame = harness.liveFrames[Int(random.next(UInt64(harness.liveFrames.count)))]
        let protection = protections[Int(random.next(UInt64(protections.count)))]
        let other = pages[Int(random.next(UInt64(pages.count)))]
        let span = PageSpan(first: min(page, other), end: max(page, other) + 1)
        if fails { harness.machine.failAt = 1 + Int(random.next(4)) }
        let before = harness.machine.refused
        do throws(Errno) {
            switch random.next(16) {
            case 0...6: try harness.enter(space, page, frame, protection, replacing: random.next(2) == 0)
            case 7: harness.remove(space, page, frame)
            case 8: harness.clear(space, span)
            case 9: harness.restrict(space, span, to: random.next(4) == 0 ? .none : protection)
            case 10: harness.removeAll(frame)
            case 11:
                harness.removeAll(frame)
                harness.world.leave(frame)
                harness.liveFrames.removeAll { $0 == frame }
                _ = harness.makeFrame()
            case 12:
                if random.next(8) == 0 {
                    harness.endSpace(space)
                    harness.machine.failAt = 0
                    _ = try harness.makeSpace()
                }
            default: break
            }
        } catch {
            #expect(error == .ENOMEM && harness.machine.refused == before + 1)
            refusals += 1
            if harness.spaces.count < 3 {
                harness.machine.failAt = 0
                _ = try harness.makeSpace()
            }
        }
        harness.machine.failAt = 0
        harness.check()
    }
    #expect(fails == (refusals > 0))
    harness.endAll()
}

@Suite struct SpaceTests {
    @Test(arguments: [1, 2, 3] as [UInt64]) func againstAModel(_ seed: UInt64) throws {
        try randomOperations(AMD64PageTable(hasGigabytePages: true), seed: seed, fails: false)
        try randomOperations(ARM64PageTable(physicalAddressBits: 48), seed: seed, fails: false)
        try randomOperations(RISCV64PageTable(hasSvpbmt: false), seed: seed, fails: false)
    }

    @Test(arguments: [4, 5, 6] as [UInt64]) func withFailingAllocations(_ seed: UInt64) throws {
        try randomOperations(AMD64PageTable(hasGigabytePages: true), seed: seed, fails: true)
        try randomOperations(RISCV64PageTable(hasSvpbmt: false), seed: seed, fails: true)
    }

    /// Each allocation of an entry that replaces another fails in turn, and nothing changes.
    @Test func eachAllocationFailsInTurn() throws {
        let harness = Harness(AMD64PageTable(hasGigabytePages: true))
        let space = try harness.makeSpace()
        let first = harness.makeFrame(), second = harness.makeFrame()
        // A table on each level, and a record.
        for page: UInt64 in [5, 1 << 25] {
            var allocation = 1
            while true {
                harness.machine.failAt = allocation
                do throws(Errno) {
                    try harness.enter(space, page, first, .read, replacing: false)
                    harness.check()
                    break
                } catch {
                    #expect(error == .ENOMEM)
                    harness.check()
                }
                allocation += 1
            }
            #expect(allocation > 1)
        }
        // The record of the new frame is taken before the old entry is cleared.
        harness.machine.failAt = 1
        let before = harness.machine.shootDowns
        #expect(throws: Errno.ENOMEM) { try harness.enter(space, 5, second, .read, replacing: true) }
        #expect(harness.machine.shootDowns == before)
        harness.check()
        harness.machine.failAt = 0
        harness.endAll()
    }

    /// What is added while a removal waits for its shoot-down stays, and the removal ends.
    @Test func mappingsThatComeMeanwhileStay() throws {
        let harness = Harness(AMD64PageTable(hasGigabytePages: true))
        let one = try harness.makeSpace(), two = try harness.makeSpace()
        let frame = harness.makeFrame()
        try harness.enter(one, 1, frame, .read, replacing: false)
        try harness.enter(two, 2, frame, .read, replacing: false)
        harness.machine.during = { [unowned harness] in try! harness.enter(one, 3, frame, .read, replacing: false) }
        var context = Sleepable()
        harness.world.removeAllMappings(frame, &context)
        harness.model[one]![1] = nil
        harness.model[two]![2] = nil
        harness.check()
        #expect(harness.model[one]![3] != nil)
        harness.endAll()
    }

    /// An entry that another has taken out may still be remembered: who enters there shoots
    /// the page down first, and who removes the same frame's mappings makes every CPU forget.
    @Test func whileARemovalIsNotShotDown() throws {
        let harness = Harness(AMD64PageTable(hasGigabytePages: true))
        let space = try harness.makeSpace()
        let old = harness.makeFrame(), new = harness.makeFrame()
        try harness.enter(space, 1, old, .read, replacing: false)
        harness.check()
        var context = Sleepable()
        harness.machine.during = { [unowned harness] in
            var context = Sleepable()
            let result = try! harness.world.enter(harness.ref(space), page: 1, frame: new, .read, .normal,
                                                  replacing: false, &context)
            #expect(result == .entered)
            #expect(harness.machine.remembered[Place(space: space, page: 1)]!.isEmpty)
        }
        harness.world.removeAllMappings(old, &context)
        harness.model[space]![1] = Mapped(frame: new, protection: .read)
        harness.check()

        harness.machine.during = { [unowned harness] in
            var context = Sleepable()
            #expect(harness.machine.everything == 0)
            harness.world.removeAllMappings(new, &context)
            #expect(harness.machine.everything == 1)
        }
        harness.world.removeAllMappings(new, &context)
        harness.model[space]![1] = nil
        harness.check()
        harness.endAll()
    }

    /// Pages far apart, each under tables of its own, and ranges with nothing between them.
    @Test func pagesThatAreFarApart() throws {
        let harness = Harness(AMD64PageTable(hasGigabytePages: true))
        let space = try harness.makeSpace()
        let frame = harness.makeFrame()
        let pages: [UInt64] = [0, 511, 512, 5 << 18, 5 << 18 + 700, 7 << 27, 255 << 27 | 0x7ff_ffff]
        for page in pages { try harness.enter(space, page, frame, .read, replacing: false) }
        harness.clear(space, PageSpan(first: 1, count: 7 << 27 - 1))
        var context = Sleepable()
        let left = pages.filter { harness.world.entry(harness.ref(space), page: $0, &context) != .none }
        #expect(left == [0, 7 << 27, 255 << 27 | 0x7ff_ffff])
        #expect(harness.machine.records.count == 3)
        // Which also looks that every table is given back.
        harness.endAll()
    }

    /// Before the first executable mapping of a frame, and again after a writable one.
    @Test func theInstructionCache() throws {
        let harness = Harness(ARM64PageTable(physicalAddressBits: 48))
        let space = try harness.makeSpace()
        let frame = harness.makeFrame()
        let run = Protection.read.union(.execute)
        try harness.enter(space, 0, frame, run, replacing: false)
        try harness.enter(space, 1, frame, run, replacing: false)
        #expect(harness.machine.instructionSyncs == 1)
        try harness.enter(space, 2, frame, Protection.read.union(.write), replacing: false)
        try harness.enter(space, 3, frame, run, replacing: false)
        #expect(harness.machine.instructionSyncs == 2)
        harness.endAll()
    }
}
