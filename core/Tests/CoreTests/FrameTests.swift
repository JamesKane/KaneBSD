// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// Memory that stands for RAM, from `base` on, with its records.
final class Arena {
    static let base: UInt64 = 1 << 30
    let pages: Int
    let memory: UnsafeMutableRawPointer
    private let records: UnsafeMutableRawPointer
    let table: FrameTable

    /// `pages` of RAM, of which the first `reserved` are not usable, in blocks of 16 MiB.
    init(pages: Int, reserved: Int = 0) {
        self.pages = pages
        memory = .allocate(byteCount: pages * 4096, alignment: 16 << 20)
        let count = (pages + 4095) / 4096 * 4096
        records = .allocate(byteCount: count * Int(FrameTable.recordSize), alignment: 8)
        records.initializeMemory(as: UInt8.self, repeating: 0xa5, count: count * Int(FrameTable.recordSize))
        table = FrameTable(records: UInt64(UInt(bitPattern: records)), base: Address(Self.base),
                           offset: UInt64(UInt(bitPattern: memory)) &- Self.base)
    }

    deinit {
        memory.deallocate()
        records.deallocate()
    }

    func lists(reserved: Int = 0) -> FrameLists {
        var runs = emptyRuns()
        var isIn = runs.append(MemoryRun(start: Address(Self.base), pages: UInt64(reserved), isUsable: false))
        isIn = runs.append(MemoryRun(start: Address(Self.base + UInt64(reserved) * 4096), pages: UInt64(pages - reserved),
                                     isUsable: true)) && isIn
        precondition(isIn)
        var lists = FrameLists(table)
        lists.fill(runs)
        return lists
    }
}

@Suite struct FrameTests {
    @Test func wordsSayWhatTheyWereMadeFrom() {
        #expect(FrameWord.absent.state == .absent && FrameWord.absent.rawValue == 0)
        #expect(FrameWord.reserved.state == .reserved)
        #expect(FrameWord.free(12).state == .free(order: 12))
        for use in [FrameUse.pageTable, .stack, .cpuArea, .mapping, .slab, .cached, .page] {
            let word = FrameWord.kernel(use, order: 7, isHead: true)
            #expect(word.state == .kernel(use) && word.order == 7 && word.isHead)
            #expect(!FrameWord.kernel(use, order: 7, isHead: false).isHead)
        }
        let slab = FrameWord.slab(zone: 255, order: 3, isHead: false)
        #expect(slab.state == .slab(head: false) && slab.zone == 255 && slab.order == 3)
        #expect(FrameWord.slab(zone: 1, order: 0, isHead: true).state == .slab(head: true))
    }

    /// A dump and the debugger go through the records a page at a time.
    @Test func eachRecordBeginsInOnePage() {
        let block = UInt64(FrameTable.recordsPerBlock) * FrameTable.recordSize
        #expect(block % 4096 == 0)
        for start in [0, 5 * block] {
            var next = UInt32(start / FrameTable.recordSize)
            for offset in stride(from: start, to: start + block, by: 4096) {
                let frames = FrameTable.frames(inPageAt: offset)
                #expect(frames.lowerBound == next && UInt64(next) * FrameTable.recordSize >= offset)
                next = frames.upperBound
                #expect(UInt64(next - 1) * FrameTable.recordSize < offset + 4096)
            }
            #expect(next == UInt32(start / FrameTable.recordSize) + FrameTable.recordsPerBlock)
        }
    }

    @Test func aPageOfAnObjectStaysWhileItIsHeld() {
        let arena = Arena(pages: 4096)
        var lists = arena.lists()
        let table = lists.table
        let before = lists.free
        for (holds, leavesAfter) in [(0, 0), (3, 0), (3, 2), (1, 1)] {
            guard let frame = lists.take(0) else { return #expect(Bool(false)) }
            table.claim(frame, order: 0, .page)
            #expect(table.mappings(frame) == (0, 0))
            table.enterObject(frame, 0x1000, page: 7)
            #expect(table.object(frame) == (0x1000, 7) && !table.isFetchable(frame))
            table.setFetchable(frame, true)
            for _ in 0..<holds { table.hold(frame) }
            #expect(table.state(frame) == .object(holds: UInt32(holds)) && table.isFetchable(frame))
            table.moveObject(frame, to: 0x2000, page: 9)
            #expect(table.object(frame) == (0x2000, 9))
            table.setMappings(frame, first: 64, last: 128)
            #expect(table.mappings(frame) == (64, 128))
            table.setMappings(frame, first: 0, last: 0)
            // It is freed once, by whichever is last.
            var freed = 0
            for dropped in 0...holds {
                if dropped == leavesAfter, table.leaveObject(frame) { freed += 1 }
                if dropped < holds, table.dropHold(frame) { freed += 1 }
            }
            #expect(freed == 1 && table.state(frame) == .kernel(.page))
            table.release(frame, order: 0)
            lists.give(frame, order: 0)
        }
        #expect(lists.free == before)
    }

    @Test func recordsOfAWholeBlockAreWritten() {
        let arena = Arena(pages: 5000)
        let lists = arena.lists(reserved: 8)
        #expect(lists.total == 4992 && lists.free == 4992)
        for frame in UInt32(0)..<8 { #expect(arena.table.state(frame) == .reserved) }
        // 5000 pages are a block and a part: the rest of the second is absent.
        for frame in UInt32(5000)..<8192 { #expect(arena.table.state(frame) == .absent) }
    }

    @Test func takingAndGivingBack() {
        let arena = Arena(pages: 1024)
        var lists = arena.lists()
        let table = arena.table
        var held: [(UInt32, UInt8)] = []
        for order in UInt8(0)...6 {
            let first = lists.take(order)!
            table.claim(first, order: order, .mapping)
            for part in first..<(first + 1 << UInt32(order)) { #expect(table.state(part) == .kernel(.mapping)) }
            #expect(table.freeOrder(first) == nil)
            held.append((first, order))
        }
        for (first, order) in held {
            table.release(first, order: order)
            lists.give(first, order: order)
        }
        #expect(lists.free == 1024 && table.freeOrder(0) == 10)
        // Inside a free block.
        #expect(table.state(1) == .free(order: FrameWord.inside))
    }

    @Test func aFrameInAnotherStateIsNotTaken() {
        let arena = Arena(pages: 64)
        _ = arena.lists(reserved: 4)
        let table = arena.table
        #expect(!table.tryTake(0, from: .free(0), to: .absent))
        #expect(table.state(0) == .reserved)
        #expect(table.tryTake(0, from: .reserved, to: .kernel(.stack, order: 0, isHead: true)))
    }

    @Test func slabFramesNameTheirHead() {
        let arena = Arena(pages: 64)
        var lists = arena.lists()
        let table = arena.table
        let first = lists.take(2)!
        table.claim(first, order: 2, .slab)
        table.makeSlab(first, order: 2, zone: 9)
        for part in first..<(first + 4) {
            let found = table.slab(holding: part)
            #expect(found?.zone == 9 && found?.head == first)
        }
        #expect(table.state(first) == .slab(head: true) && table.state(first + 1) == .slab(head: false))
        table.endSlab(first, order: 2, zone: 9)
        #expect(table.slab(holding: first) == nil)
        table.release(first, order: 2)
        lists.give(first, order: 2)
        #expect(lists.free == 64)
    }

    @Test func theCacheMovesHalfItsFrames() {
        let arena = Arena(pages: 256)
        var lists = arena.lists()
        let table = arena.table
        var cache = FrameCache()
        #expect(cache.take(.stack, table) == nil)
        cache.fill(from: &lists)
        #expect(cache.count == 32 && lists.free == 224)
        var held: [UInt32] = []
        while let frame = cache.take(.stack, table) {
            #expect(table.state(frame) == .kernel(.stack))
            held.append(frame)
        }
        #expect(held.count == 32 && Set(held).count == 32)
        for _ in 0..<40 {
            let frame = lists.take(0)!
            table.claim(frame, order: 0, .mapping)
            held.append(frame)
        }
        var given = 0
        for frame in held where cache.count < FrameCache.capacity {
            cache.give(frame, table)
            #expect(table.state(frame) == .kernel(.cached))
            given += 1
        }
        cache.drain(into: &lists)
        #expect(cache.count == 32)
        for frame in held[given...] {
            table.release(frame, order: 0)
            lists.give(frame, order: 0)
        }
        cache.drain(into: &lists)
        #expect(cache.count == 0 && lists.free == 256)
    }

    @Test func theLastOfARunMayBeShortOfMemory() {
        let arena = Arena(pages: 20)
        var lists = arena.lists()
        var cache = FrameCache()
        cache.fill(from: &lists)
        #expect(cache.count == 20 && lists.free == 0)
    }
}
