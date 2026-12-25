// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Testing

/// So that a failure comes again.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ state >> 31) &* 0x9e37_79b9_7f4a_7c15
    }
}

/// Tables in ordinary memory, at made-up physical addresses.
private final class Pages {
    var tables: [UInt64: UnsafeMutablePointer<UInt64>] = [:]
    var limit = Int.max

    func add() -> UInt64? {
        guard tables.count < limit else { return nil }
        let at = 0x4000_0000 + UInt64(tables.count) * 4096
        let page = UnsafeMutablePointer<UInt64>.allocate(capacity: 512)
        page.initialize(repeating: 0, count: 512)
        tables[at] = page
        return at
    }
    deinit { for page in tables.values { page.deallocate() } }
}

private struct HostTables: TableMemory {
    let pages: Pages

    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot {
        precondition(index >= 0 && index < 512)
        return TableSlot(at: UnsafeMutableRawPointer(pages.tables[table.rawValue]! + index))
    }

    mutating func addTable<Layout: PageTableLayout>(at slot: TableSlot, _ layout: Layout) throws(Errno) {
        guard let at = pages.add() else { throw .ENOMEM }
        slot.set(layout.table(Address(at)))
    }
}

private struct Leaf: Equatable {
    var virtual: UInt64
    var size: UInt64
    var physical: UInt64
    var access: Access
    var type: MemoryType
}

/// The slow second walker: every leaf of the whole tree, found entry by entry. Addresses are
/// without the bits above those that the tables translate.
private func leaves<Layout: PageTableLayout>(_ layout: Layout, _ pages: Pages, table: UInt64, level: Int,
                                             prefix: UInt64, into found: inout [Leaf]) {
    for index in 0..<512 {
        let bits = pages.tables[table]![index]
        let virtual = prefix + UInt64(index) << (12 + 9 * UInt64(level))
        switch layout.decode(PageTableEntry(bits: bits), level: level) {
        case .none, .kept: break
        case .table(let below): leaves(layout, pages, table: below.rawValue, level: level - 1, prefix: virtual, into: &found)
        case .leaf(let physical, let access, let type):
            found.append(Leaf(virtual: virtual, size: 1 << (12 + 9 * UInt64(level)), physical: physical.rawValue,
                              access: access, type: type))
        }
    }
}

private func translated<Layout: PageTableLayout>(_ layout: Layout) -> UInt64 {
    (1 << (12 + 9 * UInt64(layout.topLevel + 1))) - 1
}

private func allLeaves<Layout: PageTableLayout>(_ layout: Layout, _ pages: Pages, _ root: UInt64) -> [Leaf] {
    var found: [Leaf] = []
    leaves(layout, pages, table: root, level: layout.topLevel, prefix: 0, into: &found)
    return found
}

private struct Mapped {
    var start: UInt64
    var length: UInt64
    var physical: UInt64
    var access: Access
    var type: MemoryType
}

/// The tree says what `model` says, no more and no less.
private func check<Layout: PageTableLayout>(_ walker: PageTableWalker<Layout>, _ pages: Pages, _ model: [Mapped],
                                            _ numbers: inout Numbers) {
    let mask = translated(walker.layout)
    let memory = HostTables(pages: pages)
    var covered: UInt64 = 0
    for leaf in allLeaves(walker.layout, pages, walker.root.rawValue) {
        let owner = model.first { leaf.virtual >= $0.start & mask && leaf.virtual - $0.start & mask < $0.length }
        guard let owner else {
            Issue.record("a leaf at \(leaf.virtual) that nothing mapped")
            return
        }
        let offset = leaf.virtual - owner.start & mask
        #expect(offset + leaf.size <= owner.length)
        #expect(leaf.physical == owner.physical + offset && leaf.access == owner.access && leaf.type == owner.type)
        covered += leaf.size
    }
    #expect(covered == model.reduce(0) { $0 + $1.length })

    for mapped in model {
        let offset = UInt64.random(in: 0..<mapped.length, using: &numbers)
        let found = walker.lookUp(mapped.start &+ offset, in: memory)
        #expect(found?.physical.rawValue == mapped.physical + offset && found?.access == mapped.access
            && found?.type == mapped.type)
        let beyond = mapped.start &+ mapped.length
        if !model.contains(where: { beyond &- $0.start < $0.length }) {
            #expect(walker.lookUp(beyond, in: memory) == nil)
        }
    }
}

private let accesses = [
    Access(.read), Access(.readWrite), Access(.readExecute), Access(.readWrite, isUser: true, isGlobal: false),
]

private func randomRanges<Layout: PageTableLayout>(_ layout: Layout, types: [MemoryType], seed: UInt64) throws(Errno) {
    var numbers = Numbers(state: seed)
    let pages = Pages()
    let walker = PageTableWalker(layout, root: Address(pages.add()!))
    var memory = HostTables(pages: pages)
    var model: [Mapped] = []
    let kernelHalf = ~(translated(layout) >> 1)
    for _ in 0..<150 {
        if model.count > 6 || (!model.isEmpty && Int.random(in: 0..<3, using: &numbers) == 0) {
            let gone = model.remove(at: Int.random(in: model.indices, using: &numbers))
            var physical: [UInt64] = []
            walker.unmap(gone.start, length: gone.length, in: memory) { physical.append($0.rawValue) }
            #expect(physical.first == gone.physical)
        } else {
            // Pieces of 4 KiB, 2 MiB or 1 GiB, near a few places, so that they meet.
            let unit: UInt64 = [4096, 4096, 2 << 20, 1 << 30][Int.random(in: 0..<4, using: &numbers)]
            // A range of gigabytes has no odd pages: they would be hundreds of thousands.
            let isHuge = unit == 1 << 30
            let length = unit * UInt64.random(in: 1...3, using: &numbers)
                + (isHuge ? 0 : 4096 * UInt64.random(in: 0...2, using: &numbers))
            let base = [0x1000_0000, kernelHalf &+ 1 << 30, kernelHalf &+ 16 << 30][Int.random(in: 0..<3, using: &numbers)]
            var start = base &+ unit * UInt64.random(in: 0..<4, using: &numbers)
            if isHuge {
                start &= ~(unit - 1)
            } else {
                start &+= 4096 * UInt64.random(in: 0...1, using: &numbers) * UInt64.random(in: 0..<600, using: &numbers)
            }
            if model.contains(where: { start < $0.start &+ $0.length && $0.start < start &+ length }) { continue }
            // Sometimes aligned alike, so that large leaves fit, and sometimes not.
            let skew = isHuge || Bool.random(using: &numbers) ? start & (unit - 1) : 4096
            let mapped = Mapped(start: start, length: length,
                                physical: unit * UInt64.random(in: 1..<64, using: &numbers) + skew,
                                access: accesses.randomElement(using: &numbers)!,
                                type: types.randomElement(using: &numbers)!)
            try walker.map(start, to: Address(mapped.physical), length: length, mapped.access, mapped.type, &memory)
            model.append(mapped)
        }
        check(walker, pages, model, &numbers)
    }
    for mapped in model { walker.unmap(mapped.start, length: mapped.length, in: memory) }
    #expect(allLeaves(layout, pages, walker.root.rawValue).isEmpty)
}

/// Sizes of the leaves that a range gets, on fresh tables.
private func sizes<Layout: PageTableLayout>(_ layout: Layout, _ start: UInt64, to: UInt64, length: UInt64,
                                            largest: Int = 2) throws(Errno) -> [UInt64: Int] {
    let pages = Pages()
    let walker = PageTableWalker(layout, root: Address(pages.add()!))
    var memory = HostTables(pages: pages)
    try walker.map(start, to: Address(to), length: length, Access(.readWrite), .normal, largest: largest, &memory)
    return allLeaves(layout, pages, walker.root.rawValue).reduce(into: [:]) { $0[$1.size, default: 0] += 1 }
}

/// Prepared and disabled leaves are no mappings, and keep what they mapped.
private func preparing<Layout: PageTableLayout>(_ layout: Layout) throws(Errno) {
    let pages = Pages()
    let walker = PageTableWalker(layout, root: Address(pages.add()!))
    var memory = HostTables(pages: pages)
    let start: UInt64 = 0x1000_0000 + 510 * 4096
    let frames: [UInt64] = [0x7000, 0x3000, 0x9000, 0x1000]
    for (index, frame) in frames.enumerated() {
        try walker.prepare(start + UInt64(index) * 4096, to: Address(frame), Access(.readWrite), .normal, &memory)
    }
    #expect(allLeaves(layout, pages, walker.root.rawValue).isEmpty && walker.lookUp(start, in: memory) == nil)
    walker.enable(start, length: 4 * 4096, in: memory)
    #expect(allLeaves(layout, pages, walker.root.rawValue).map(\.physical) == frames)
    walker.disable(start, length: 4 * 4096, in: memory)
    #expect(allLeaves(layout, pages, walker.root.rawValue).isEmpty)
    var found: [UInt64] = []
    walker.unmap(start, length: 4 * 4096, in: memory) { found.append($0.rawValue) }
    #expect(found == frames)
    walker.enable(start, length: 4 * 4096, in: memory)
    #expect(allLeaves(layout, pages, walker.root.rawValue).isEmpty)
}

private func refusals<Layout: PageTableLayout>(_ layout: Layout) throws(Errno) {
    let pages = Pages()
    let walker = PageTableWalker(layout, root: Address(pages.add()!))
    var memory = HostTables(pages: pages)
    let access = Access(.read)
    try walker.map(0x20_0000, to: Address(0x20_0000), length: 2 << 20, access, .normal, &memory)
    // Over a large leaf, into one, and over a page.
    for (start, length): (UInt64, UInt64) in [(0x20_0000, 4096), (0x30_0000, 4096), (0x1f_f000, 8192)] {
        #expect(throws: Errno.EEXIST) { () throws(Errno) in
            try walker.map(start, to: Address(0x1000), length: length, access, .normal, &memory)
        }
    }
    #expect(throws: Errno.EEXIST) { () throws(Errno) in
        try walker.prepare(0x1f_f000, to: Address(0x1000), access, .normal, &memory)
    }
    pages.limit = pages.tables.count
    #expect(throws: Errno.ENOMEM) { () throws(Errno) in
        try walker.map(1 << 32, to: Address(0x1000), length: 4096, access, .normal, &memory)
    }
}

private func everything<Layout: PageTableLayout>(_ layout: Layout, types: [MemoryType]) throws(Errno) {
    for seed in 1...6 as ClosedRange<UInt64> { try randomRanges(layout, types: types, seed: seed) }
    try preparing(layout)
    try refusals(layout)
}

@Suite struct PageTableWalkerTests {
    /// What `kept` made is not a mapping, and the walker leaves it where it is.
    @Test func aKeptEntryIsLeftAlone() throws {
        let layouts: [any PageTableLayout] = [AMD64PageTable(hasGigabytePages: true),
                                              ARM64PageTable(physicalAddressBits: 48), RISCV64PageTable(hasSvpbmt: false)]
        for layout in layouts { try keptEntry(layout) }
    }

    private func keptEntry<Layout: PageTableLayout>(_ layout: Layout) throws {
        let pages = Pages()
        var tables = HostTables(pages: pages)
        let walker = PageTableWalker(layout, root: Address(pages.add()!))
        let at: UInt64 = 0x4000_0000
        try walker.map(at, to: Address(0x10_0000), length: 3 * 4096, Access(.readWrite), .normal, &tables)
        let middle = walker.find(at + 4096, in: tables).slot
        let kept = layout.kept(Address(0x20_0000))
        middle.set(kept)
        #expect(walker.lookUp(at + 4096, in: tables) == nil)
        #expect(throws: Errno.EEXIST) {
            try walker.map(at + 4096, to: Address(0x10_0000), length: 4096, Access(.read), .normal, &tables)
        }
        walker.disable(at, length: 3 * 4096, in: tables)
        walker.enable(at, length: 3 * 4096, in: tables)
        #expect(middle.entry == kept)
        var freed: [UInt64] = []
        walker.unmap(at, length: 3 * 4096, in: tables) { freed.append($0.rawValue) }
        #expect(freed == [0x10_0000, 0x10_2000])
        #expect(middle.entry == kept)
    }

    @Test(arguments: [false, true]) func amd64(_ hasGigabytePages: Bool) throws {
        let layout = AMD64PageTable(hasGigabytePages: hasGigabytePages)
        try everything(layout, types: [.normal, .writeCombining, .device])
        let found = try sizes(layout, 1 << 30, to: 2 << 30, length: 1 << 30 + 2 << 20 + 4096)
        #expect(found == (hasGigabytePages ? [1 << 30: 1, 2 << 20: 1, 4096: 1] : [2 << 20: 513, 4096: 1]))
        // To the last address there is.
        #expect(try sizes(layout, 0xffff_ffff_c000_0000, to: 0, length: 1 << 30)
            == (hasGigabytePages ? [1 << 30: 1] : [2 << 20: 512]))
    }

    @Test func arm64() throws {
        let layout = ARM64PageTable(physicalAddressBits: 48)
        try everything(layout, types: [.normal, .writeCombining, .device])
        #expect(try sizes(layout, 1 << 30, to: 2 << 30, length: 1 << 30 + 2 << 20 + 4096) == [1 << 30: 1, 2 << 20: 1, 4096: 1])
        #expect(try sizes(layout, 1 << 30, to: 2 << 30, length: 4 << 20, largest: 0) == [4096: 1024])
    }

    @Test(arguments: [false, true]) func riscv64(_ hasSvpbmt: Bool) throws {
        let layout = RISCV64PageTable(hasSvpbmt: hasSvpbmt)
        try everything(layout, types: hasSvpbmt ? [.normal, .writeCombining, .device] : [.normal, .device])
        #expect(try sizes(layout, 1 << 30, to: 2 << 30, length: 1 << 30 + 2 << 20 + 4096) == [1 << 30: 1, 2 << 20: 1, 4096: 1])
        // Aligned for 2 MiB by one address and not by the other: pages.
        #expect(try sizes(layout, 1 << 30, to: 4096, length: 2 << 20) == [4096: 512])
    }
}
