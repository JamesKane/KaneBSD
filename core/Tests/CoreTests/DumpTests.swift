// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KBCore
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

/// Physical memory in pieces of a page, each made at its first use.
private final class Memory {
    var pages: [UInt64: UnsafeMutablePointer<UInt64>] = [:]
    var nextTable: UInt64 = 0x100

    func words(_ page: UInt64) -> UnsafeMutablePointer<UInt64> {
        if let found = pages[page] { return found }
        let made = UnsafeMutablePointer<UInt64>.allocate(capacity: 512)
        made.initialize(repeating: 0, count: 512)
        pages[page] = made
        return made
    }
    func store(_ address: UInt64, _ value: UInt64) { words(address >> 12)[Int(address & 4095) / 8] = value }
    deinit { for page in pages.values { page.deallocate() } }
}

private struct HostTables: TableMemory {
    let memory: Memory

    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot {
        TableSlot(at: UnsafeMutableRawPointer(memory.words(table.rawValue >> 12) + index))
    }

    mutating func addTable<Layout: PageTableLayout>(at slot: TableSlot, _ layout: Layout) throws(Errno) {
        memory.nextTable += 1
        _ = memory.words(memory.nextTable)
        slot.set(layout.table(Address(memory.nextTable * 4096)))
    }
}

private struct Source: DumpSource {
    var memory: Memory
    var categories: [DumpCategory: [UInt64]] = [:]
    var cpus: [DumpCpu] = []
    var threads: [DumpThread] = []
    var panic = ""

    func forEachPage(of category: DumpCategory, _ body: (UInt64) -> Void) {
        for page in categories[category] ?? [] { body(page) }
    }
    func isReadable(_ page: UInt64) -> Bool { memory.pages[page] != nil }
    func copy(_ page: UInt64, to: UnsafeMutableRawPointer) {
        to.copyMemory(from: UnsafeRawPointer(memory.pages[page]!), byteCount: 4096)
    }
    func forEachCpu(_ body: (DumpCpu) -> Void) { cpus.forEach(body) }
    func forEachThread(_ body: (DumpThread) -> Void) { threads.forEach(body) }
    func copyPanic(to: UnsafeMutableRawPointer, capacity: Int) -> Int {
        let bytes = Array(panic.utf8.prefix(capacity))
        bytes.withUnsafeBytes { to.copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }
        return bytes.count
    }
}

private func header(isa: UInt32 = 1, root: UInt64 = 0, ring: UInt64 = 0, capacity: UInt64 = 0, written: UInt64 = 0) -> DumpHeader {
    var id = InlineArray<20, UInt8>(repeating: 0)
    for index in 0..<20 { id[index] = UInt8(index + 1) }
    return DumpHeader(isa: isa, buildId: id, root: root, directMapBase: 0, map: .amd64, panicCpu: 1, aCpuDidNotStop: false,
                      messages: ring, messagesCapacity: capacity, messagesWritten: written)
}

/// The dump that the writer makes in an area of `size` bytes.
private func written<S: DumpSource>(_ source: S, size: Int, _ header: DumpHeader) -> (bytes: [UInt8], isCutShort: Bool)? {
    // Aligned to a page, and filled with what is not zero, as RAM may be.
    let area = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
    defer { area.deallocate() }
    area.initializeMemory(as: UInt8.self, repeating: 0xa5, count: size)
    guard let done = DumpWriter.write(into: area, size: size, header, source) else { return nil }
    #expect(done.length <= size)
    return (Array(UnsafeRawBufferPointer(start: area, count: done.length)), done.isCutShort)
}

/// A kernel's memory in small: page tables of one ISA, a message ring, two CPUs' stacks and
/// a thread's.
private struct Example {
    let memory = Memory()
    var source: Source
    var header_: DumpHeader
    let message = "one line\npanic: it broke\n  backtrace:\n    0xffff000000001235\nKaneBSD: stopped after a panic\n"

    static var high: UInt64 { 0xffff_ffc0_0000_0000 }

    init<Layout: PageTableLayout>(_ layout: Layout, isa: UInt32) throws {
        let memory = memory
        var tables = HostTables(memory: memory)
        let root: UInt64 = 0x100
        _ = memory.words(root)
        let walker = PageTableWalker(layout, root: Address(root * 4096))
        // Four pages of the kernel at `high`: the ring, two stacks, and a thread's.
        try walker.map(Self.high, to: Address(0x20_0000), length: 4 * 4096, Access(.readWrite), .normal, &tables)
        // And a large leaf.
        try walker.map(Self.high + 0x20_0000, to: Address(0x40_0000), length: 2 << 20, Access(.readWrite), .normal, &tables)

        // The ring of 4096 bytes has wrapped.
        let written = 4096 * 3 + 100
        var ring = [UInt8](repeating: 0x2e, count: 4096)
        let text = Array(message.utf8)
        for (index, byte) in text.enumerated() { ring[(written - text.count + index) % 4096] = byte }
        ring.withUnsafeBytes { UnsafeMutableRawPointer(memory.words(0x200)).copyMemory(from: $0.baseAddress!, byteCount: 4096) }

        /// A frame record at `at`, with the next one and a return address.
        func frame(_ at: UInt64, _ next: UInt64, _ address: UInt64) {
            let record = isa == 3 ? at - 16 : at
            let physical = 0x20_0000 + (record - Self.high)
            memory.store(physical, next)
            memory.store(physical + 8, address)
        }
        let first = Self.high + 0x1100, second = Self.high + 0x1200
        frame(first, second, Self.high + 0x501)
        frame(second, 0, Self.high + 0x601)
        // CPU 1's goes from one stack to another below it, and then in a circle.
        let other = Self.high + 0x2800
        frame(other, Self.high + 0x1300, Self.high + 0x701)
        frame(Self.high + 0x1300, other, Self.high + 0x801)
        // A thread that was switched from.
        let sp = Self.high + 0x3000
        let (framePointerAt, pcAt): (UInt64, UInt64) = isa == 1 ? (40, 48) : isa == 2 ? (0, 8) : (8, 0)
        memory.store(0x20_3000 + framePointerAt, first)
        memory.store(0x20_3000 + pcAt, Self.high + 0x901)
        memory.store(0x40_0000 + 0x12_3458, 0xfeed_face)

        source = Source(memory: memory)
        source.panic = "panic: it broke\n  backtrace:\n    0xffff000000001235\n"
        source.categories[.messages] = [0x200]
        source.categories[.imageData] = [0x200, 0x201, 0x202, 0x203, 0x523]
        source.categories[.pageTables] = Array(0x100...memory.nextTable)
        var cpu = DumpCpu()
        cpu.flags = DumpCpu.panicked
        cpu.framePointer = first
        source.cpus.append(cpu)
        cpu = DumpCpu()
        cpu.id = 1
        cpu.hardwareId = 7
        cpu.flags = DumpCpu.stopped
        cpu.pc = Self.high + 0xa00
        cpu.framePointer = other
        cpu.frame[35] = 99
        source.cpus.append(cpu)
        var thread = DumpThread()
        thread.id = 100_001
        for (index, byte) in "swapper".utf8.enumerated() { thread.name[index] = byte }
        thread.savedStackPointer = sp
        source.threads.append(thread)
        header_ = header(isa: isa, root: root * 4096, ring: Self.high, capacity: 4096, written: UInt64(written))
    }
}

private let layouts: [UInt32] = [1, 2, 3]

private func example(_ isa: UInt32) throws -> Example {
    switch isa {
    case 1: try Example(AMD64PageTable(hasGigabytePages: true), isa: 1)
    case 2: try Example(ARM64PageTable(physicalAddressBits: 48), isa: 2)
    default: try Example(RISCV64PageTable(hasSvpbmt: false), isa: 3)
    }
}

/// Everything that reads a dump, for damaged ones.
private func readAll(_ bytes: [UInt8]) {
    do throws(DumpError) {
        let dump = try Dump(bytes)
        _ = dump.report(names: [:])
        _ = dump.addresses
        _ = dump.word(at: Example.high + 0x20_0000 + 0x12_3458)
    } catch {
        #expect(!error.message.isEmpty)
    }
}

@Suite struct DumpTests {
    @Test(arguments: layouts) func whatIsWrittenIsReadBack(_ isa: UInt32) throws {
        let example = try example(isa)
        let found = try #require(written(example.source, size: 1 << 20, example.header_))
        #expect(!found.isCutShort)
        let dump = try Dump(found.bytes)
        #expect(dump.problems.isEmpty && !dump.isCutShort && !dump.aCpuDidNotStop)
        #expect(dump.isa == [ISA.amd64, .arm64, .riscv64][Int(isa) - 1])
        #expect(dump.buildId == (1...20).map { UInt8($0) })
        #expect(dump.panicCpu == 1 && dump.panic == example.source.panic)
        #expect(dump.cpus.map(\.id) == [0, 1])
        #expect(dump.cpus[1].hardwareId == 7 && dump.cpus[1].frame[35] == 99 && dump.cpus[1].isStopped)
        #expect(dump.threads.map(\.name) == ["swapper"] && dump.threads[0].cpu == nil)

        // Through the dump's own page tables, a small leaf and a large one.
        #expect(dump.physical(of: Example.high + 0x2008) == 0x20_2008)
        #expect(dump.word(at: Example.high + 0x20_0000 + 0x12_3458) == 0xfeed_face)
        #expect(dump.physical(of: Example.high + 0x5000) == nil)
        #expect(dump.physical(of: 0x1000) == nil)
        // Mapped, but not saved.
        #expect(dump.physical(of: Example.high + 0x20_0000) == 0x40_0000)
        #expect(dump.word(at: Example.high + 0x20_0000) == nil)

        let high = Example.high
        #expect(dump.backtrace(of: dump.cpus[0]).map(\.address) == [high + 0x501, high + 0x601])
        #expect(dump.backtrace(of: dump.cpus[0]).map(\.lookUp) == [high + 0x500, high + 0x600])
        #expect(dump.backtrace(of: dump.cpus[1]).map(\.address) == [high + 0xa00, high + 0x701, high + 0x801])
        #expect(dump.backtrace(of: dump.threads[0]).map(\.address) == [high + 0x901, high + 0x501, high + 0x601])

        let ring = dump.messageText
        #expect(ring.utf8.count == 4096 && ring.hasSuffix(example.message))
        let report = dump.report(names: [0xffff_0000_0000_1234: ["broke() at a.swift:3"]])
        #expect(report.contains("== panic, on CPU 1\npanic: it broke\n  backtrace:\n    0xffff000000001235  broke() at a.swift:3"))
        #expect(report.contains("== CPU 1, hardware id 7: stopped"))
        #expect(report.contains("== thread 100001 swapper, state 0"))
    }

    @Test func thePagesAreSortedAndTakenOnce() throws {
        let memory = Memory()
        var source = Source(memory: memory)
        for page: UInt64 in [5, 9, 6, 100, 101] { memory.store(page * 4096, page) }
        source.categories[.stacks] = [101, 100, 5]
        source.categories[.zones] = [9, 6, 5, 101, 77]  // 77 cannot be read
        let found = try #require(written(source, size: 1 << 20, header()))
        let dump = try Dump(found.bytes)
        #expect(dump.pageCount == 5 && !dump.isCutShort)
        for page: UInt64 in [5, 9, 6, 100, 101] { #expect(dump.physicalWord(page * 4096) == page) }
        #expect(dump.physicalWord(7 * 4096) == nil && dump.physicalWord(77 * 4096) == nil)
    }

    /// When there is no more room, what comes later in the order is left out.
    @Test func theOrderDecidesWhatIsSaved() throws {
        let memory = Memory()
        var source = Source(memory: memory)
        let order: [DumpCategory] = [.messages, .imageData, .cpuAreas, .stacks, .pageTables, .frameRecords, .zones]
        // Lower pages for what comes later, so that sorting alone would keep the wrong ones.
        for (place, category) in order.enumerated() {
            let first = UInt64(1000 - place * 100)
            source.categories[category] = (first..<first + 4).map { $0 }
            for page in first..<first + 4 { memory.store(page * 4096, page) }
        }
        for room in 1..<30 {
            guard let found = written(source, size: 4096 * 3 + room * 4128, header()) else { continue }
            let dump = try Dump(found.bytes)
            let count = Int(dump.pageCount)
            #expect(count <= room && dump.problems.isEmpty)
            #expect(found.isCutShort == (count < 28) && dump.isCutShort == found.isCutShort)
            let wanted = order.flatMap { source.categories[$0]! }.prefix(count)
            for page in wanted { #expect(dump.physicalWord(page * 4096) == page, "\(room) \(page)") }
        }
    }

    @Test func anAreaThatIsTooSmall() {
        let memory = Memory()
        #expect(written(Source(memory: memory), size: 4096, header()) == nil)
        #expect(written(Source(memory: memory), size: 8192, header()) == nil)
    }

    @Test func aChoiceThatIsFull() {
        var slots = [UInt64](repeating: 7, count: 8)
        slots.withUnsafeMutableBufferPointer { buffer in
            var choice = PageChoice(slots: buffer.baseAddress!, capacity: 4)
            for page: UInt64 in [40, 30, 40, 20, 10] { choice.add(page) }
            #expect(!choice.isCutShort && choice.count == 4)
            choice.add(30)
            #expect(!choice.isCutShort)
            choice.add(5)
            #expect(choice.isCutShort && choice.count == 4)
            choice.sort()
            #expect((0..<4).map { choice.page($0) } == [10, 20, 30, 40])
        }
    }

    @Test func manyPagesAreSorted() {
        var numbers = Numbers(state: 3)
        var slots = [UInt64](repeating: 0, count: 4096)
        slots.withUnsafeMutableBufferPointer { buffer in
            var choice = PageChoice(slots: buffer.baseAddress!, capacity: 2048)
            var model: Set<UInt64> = []
            for _ in 0..<1500 {
                let page = numbers.next() % 4000
                choice.add(page)
                model.insert(page)
            }
            #expect(choice.count == model.count)
            choice.sort()
            #expect((0..<choice.count).map { choice.page($0) } == model.sorted())
        }
    }

    @Test(arguments: layouts) func aDumpThatIsCutShort(_ isa: UInt32) throws {
        let example = try example(isa)
        let whole = try #require(written(example.source, size: 1 << 20, example.header_)).bytes
        var lengths = Array(0..<300) + Array(stride(from: 300, to: whole.count, by: 509))
        lengths.append(whole.count - 1)
        for length in lengths {
            let bytes = Array(whole.prefix(length))
            readAll(bytes)
            if let dump = try? Dump(bytes) {
                #expect(dump.problems.contains { $0.hasPrefix("the file is cut short") })
            } else {
                #expect(length < 240)
            }
        }
    }

    @Test(arguments: layouts) func aDumpThatIsAltered(_ isa: UInt32) throws {
        let example = try example(isa)
        let whole = try #require(written(example.source, size: 1 << 20, example.header_)).bytes
        // Every field of the header, with numbers at the edges.
        let values: [UInt64] = [0, 1, 7, 4096, 1 << 32, 1 << 52, .max, .max - 4095]
        for offset in stride(from: 0, to: 240, by: 4) {
            for value in values {
                var bytes = whole
                for index in 0..<min(8, 240 - offset) { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
                readAll(bytes)
            }
        }
        // The runs, and then bytes anywhere.
        var numbers = Numbers(state: UInt64(isa))
        let runs = Int(whole[176]) | Int(whole[177]) << 8 | Int(whole[178]) << 16
        for _ in 0..<400 {
            var bytes = whole
            for _ in 0..<4 { bytes[runs + Int(numbers.next() % 32)] = UInt8(truncatingIfNeeded: numbers.next()) }
            readAll(bytes)
        }
        for _ in 0..<600 {
            var bytes = whole
            // Mostly in the tables that say where things are: the parts before the pages.
            let limit = numbers.next() & 1 == 0 ? 4096 * 3 : bytes.count
            for _ in 0..<8 { bytes[Int(numbers.next() % UInt64(limit))] = UInt8(truncatingIfNeeded: numbers.next()) }
            readAll(bytes)
        }
    }

    @Test func whatIsNoDump() {
        #expect(throws: DumpError.self) { try Dump([]) }
        #expect(throws: DumpError.self) { try Dump([UInt8](repeating: 0, count: 8192)) }
    }

    @Test func findsTheLastPanic() {
        func find(_ text: String, capacity: UInt64 = 64, before: Int = 0) -> String? {
            let all = Array((String(repeating: "x", count: before) + text).utf8)
            var ring = [UInt8](repeating: 0, count: Int(capacity))
            for (index, byte) in all.enumerated() { ring[index % Int(capacity)] = byte }
            return DumpWriter.lastPanic(written: UInt64(all.count), capacity: capacity) { ring[Int($0 % capacity)] }
                .map { String(decoding: all[Int($0.start)..<Int($0.start) + $0.length], as: UTF8.self) }
        }
        #expect(find("a\npanic: one\n") == "panic: one\n")
        #expect(find("panic: first") == "panic: first")
        #expect(find("panic: one\npanic: two\nat x\n") == "panic: two\nat x\n")
        #expect(find("\nnot a panic: here\n") == nil)
        #expect(find("panic") == nil)
        #expect(find("") == nil)
        // Also where the ring has wrapped, and where its start is gone.
        #expect(find("\npanic: z\n", before: 500) == "panic: z\n")
        #expect(find("panic: z " + String(repeating: "y", count: 70)) == nil)
    }
}

// MARK: The area

private func map(_ entries: [(type: UInt32, start: UInt64, pages: UInt64, attributes: UInt64)]) -> [UInt8] {
    var bytes: [UInt8] = []
    for entry in entries {
        for word in [UInt64(entry.type), entry.start, 0, entry.pages, entry.attributes, 0] {
            for index in 0..<8 { bytes.append(UInt8(truncatingIfNeeded: word >> (8 * index))) }
        }
    }
    return bytes
}

private func area(_ entries: [(type: UInt32, start: UInt64, pages: UInt64, attributes: UInt64)],
                  excluding: [MemoryExclusion] = [], lowLimit: UInt64 = 0, directSize: UInt64 = 64 << 40,
                  megabytes: UInt64 = 1) -> UInt64? {
    DumpWriter.chooseArea(map: map(entries).span, stride: 48, excluding: excluding.span, lowLimit: lowLimit,
                          directSize: directSize, bytes: megabytes << 20)?.rawValue
}

@Suite struct DumpAreaTests {
    private let megabyte: UInt64 = 1 << 20

    @Test func theTopOfTheConventionalMemory() {
        #expect(area([(7, 0, 4096, 0xf), (7, 32 << 20, 1024, 0xf), (4, 36 << 20, 1024, 0xf)]) == 35 * megabyte)
        // Unsorted, and in pieces that touch.
        #expect(area([(7, 10 << 20, 128, 0), (7, (10 << 20) - 128 * 4096, 128, 0), (7, 0, 16, 0)]) == 10 * megabyte - 512 * 1024)
    }

    @Test func notWhatIsOtherwiseUsed() {
        let ram: (UInt32, UInt64, UInt64, UInt64) = (7, 0, 16384, 0xf)  // 64 MiB
        #expect(area([ram]) == 63 * megabyte)
        #expect(area([ram, (2, 63 << 20, 1, 0xf)]) == 62 * megabyte)
        #expect(area([ram], excluding: [MemoryExclusion(start: Address(62 << 20 + 4096), bytes: 1)]) == 63 * megabyte)
        #expect(area([ram], excluding: [MemoryExclusion(start: Address(60 << 20), bytes: 4 << 20)]) == 59 * megabyte)
        #expect(area([ram], excluding: [MemoryExclusion(start: Address(63 << 20 + 8192), bytes: 1)], megabytes: 2)
                == 61 * megabyte + 8192)
        // Special-purpose memory and the runtime's is not taken.
        #expect(area([ram, (7, 1 << 30, 16384, 0x4_0000), (7, 2 << 30, 16384, 1 << 63)]) == 63 * megabyte)
        // Memory that only the loader and boot services have is not conventional.
        #expect(area([(4, 0, 16384, 0xf)]) == nil)
    }

    @Test func withinTheDirectMapAndAboveTheLimit() {
        let gigabyte: UInt64 = 1 << 30
        let entries: [(UInt32, UInt64, UInt64, UInt64)] = [(7, gigabyte, 4096, 0), (7, 10 * gigabyte, 4096, 0)]
        #expect(area(entries, directSize: 4 * gigabyte) == gigabyte + 15 * megabyte)
        #expect(area(entries) == 10 * gigabyte + 15 * megabyte)
        #expect(area([(7, 0, 512, 0)], lowLimit: 1 << 20) == 1 * megabyte)
        #expect(area([(7, 0, 256, 0)], lowLimit: 1 << 20) == nil)
        #expect(area([(7, 0, 256, 0)], megabytes: 2) == nil)
        #expect(area([]) == nil)
        // A length that runs past the last address does not wrap around.
        #expect(area([(7, 1 << 40, .max, 0)], directSize: 1 << 30) == (1 << 40) + gigabyte - megabyte)
    }
}
