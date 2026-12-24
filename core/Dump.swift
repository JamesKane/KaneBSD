// SPDX-License-Identifier: BSD-2-Clause
import Arch
#if hasFeature(Embedded)
import ArchC
import CFoundation
import Synchronization
#endif
import KernelFoundation

// The crash dump (docs/lld/kernel-layout.md, The crash dump). The format, the choice of
// pages and the writer are compiled on the host too, and tested there with the reader,
// tools/Sources/KBCore/DumpReader.swift.
//
// Little-endian, written from start to end: the header's page; the panic's text; the CPUs;
// the threads; the runs; then, from a page's boundary, the pages of the runs.

/// What is saved, in this order until there is no more room.
public enum DumpCategory: UInt8, Sendable {
    case messages, imageData, cpuAreas, stacks, pageTables, frameRecords, zones

    public static var count: Int { 7 }
}

/// What a CPU was doing.
public struct DumpCpu: Sendable {
    public var id: UInt32 = 0
    /// `panicked`, `stopped`, `didNotStop`, `notStarted`.
    public var flags: UInt32 = 0
    public var hardwareId: UInt64 = 0
    public var thread: UInt64 = 0
    public var pc: UInt64 = 0
    public var framePointer: UInt64 = 0
    public var stackPointer: UInt64 = 0
    /// The trap frame as it is, in words. Zeros where there is none.
    public var frame = InlineArray<36, UInt64>(repeating: 0)

    public static var size: Int { 336 }
    public static var panicked: UInt32 { 1 }
    public static var stopped: UInt32 { 2 }
    public static var didNotStop: UInt32 { 4 }
    public static var notStarted: UInt32 { 8 }

    public init() {}
}

/// A thread, as `forEachThread` gives it.
public struct DumpThread: Sendable {
    public var id: UInt32 = 0
    /// As stock's, with a zero byte after a shorter one.
    public var name = InlineArray<20, UInt8>(repeating: 0)
    public var state: UInt32 = 0
    /// All ones: none.
    public var cpu: UInt32 = .max
    public var savedStackPointer: UInt64 = 0
    public var stackLow: UInt64 = 0
    public var stackHigh: UInt64 = 0

    public static var size: Int { 56 }

    public init() {}
}

#if hasFeature(Embedded)
/// Every thread there is. It takes no lock: the other CPUs are stopped when it is called.
func forEachDumpThread(_ body: (DumpThread) -> Void) {
    // Sound: the caller has stopped the others.
    unsafe forEachStoppedThread { thread in
        var found = DumpThread()
        found.id = UInt32(bitPattern: thread.id)
        found.name = thread.name.bytes
        found.state = UInt32(truncatingIfNeeded: thread.core.state.load(.relaxed))
        if let cpu = CpuField.cpu(thread.core.onCpu.load(.relaxed)) { found.cpu = UInt32(cpu) }
        let top = thread.stackTop.load(ordering: .relaxed)
        if top != 0 {
            let stack = stack_of(top - 8)
            (found.stackLow, found.stackHigh) = (stack.low, stack.high)
            // Its top word is where a switch leaves the stack pointer.
            found.savedStackPointer = readKernelWord(top - 8) ?? 0
        }
        body(found)
    }
}
#endif

/// What the header says beyond the sizes of the parts.
public struct DumpHeader: Sendable {
    /// 1 amd64, 2 arm64, 3 riscv64.
    public var isa: UInt32
    public var buildId: InlineArray<20, UInt8>
    public var root: UInt64
    public var directMapBase: UInt64
    public var map: AddressMap
    public var panicCpu: UInt32
    public var aCpuDidNotStop: Bool
    public var messages: UInt64
    public var messagesCapacity: UInt64
    public var messagesWritten: UInt64

    public init(isa: UInt32, buildId: InlineArray<20, UInt8>, root: UInt64, directMapBase: UInt64, map: AddressMap,
                panicCpu: UInt32, aCpuDidNotStop: Bool, messages: UInt64, messagesCapacity: UInt64,
                messagesWritten: UInt64) {
        self.isa = isa
        self.buildId = buildId
        self.root = root
        self.directMapBase = directMapBase
        self.map = map
        self.panicCpu = panicCpu
        self.aCpuDidNotStop = aCpuDidNotStop
        self.messages = messages
        self.messagesCapacity = messagesCapacity
        self.messagesWritten = messagesWritten
    }
}

/// Where the dump's contents come from. Pages are named by their physical page number.
public protocol DumpSource {
    /// Every page of the category. Pages may be named more than once.
    func forEachPage(of category: DumpCategory, _ body: (UInt64) -> Void)
    /// Whether all of the page can be read.
    func isReadable(_ page: UInt64) -> Bool
    /// Copies 4096 bytes of a readable page.
    func copy(_ page: UInt64, to: UnsafeMutableRawPointer)
    func forEachCpu(_ body: (DumpCpu) -> Void)
    func forEachThread(_ body: (DumpThread) -> Void)
    /// Copies the text of the panic. Returns its length.
    func copyPanic(to: UnsafeMutableRawPointer, capacity: Int) -> Int
}

/// The set of pages that are saved, in memory of the caller's, and then the sorted list of
/// them. A page is taken once. When the room is used up, further ones are refused.
@safe public struct PageChoice {
    private let slots: UnsafeMutablePointer<UInt64>
    private let slotCount: Int
    public let capacity: Int
    public private(set) var count = 0
    /// A page was refused.
    public private(set) var isCutShort = false

    /// `slots` has room for `2 * capacity` words, which this fills with zeros.
    @unsafe public init(slots: UnsafeMutablePointer<UInt64>, capacity: Int) {
        // Sound: only stored; the caller vouches for it.
        unsafe self.slots = slots
        self.capacity = capacity
        slotCount = 2 * capacity
        // Sound: the caller's memory, of that many words.
        unsafe slots.initialize(repeating: 0, count: 2 * capacity)
    }

    /// The slot's word: a page's number plus one, or 0.
    private subscript(_ index: Int) -> UInt64 {
        // Sound: below `slotCount`, in the memory that `init`'s caller gave.
        get { unsafe slots[index] }
        // Sound: the same.
        set { unsafe slots[index] = newValue }
    }

    public mutating func add(_ page: UInt64) {
        guard slotCount > 0 else { return isCutShort = true }
        var index = Int(truncatingIfNeeded: (page &* 0x9e37_79b9_7f4a_7c15) >> 16 % UInt64(slotCount))
        // At most half are taken, so an empty one is near.
        while self[index] != 0 {
            if self[index] == page &+ 1 { return }
            index = index + 1 == slotCount ? 0 : index + 1
        }
        guard count < capacity else { return isCutShort = true }
        self[index] = page &+ 1
        count += 1
    }

    /// The pages move to the front, sorted. Nothing can be added after this.
    public mutating func sort() {
        var front = 0
        for index in 0..<slotCount where self[index] != 0 {
            self[front] = self[index] &- 1
            front += 1
        }
        // A heap sort: no memory, and no recursion.
        var start = count / 2
        while start > 0 {
            start -= 1
            sink(start, count)
        }
        var end = count
        while end > 1 {
            end -= 1
            swap(0, end)
            sink(0, end)
        }
    }

    private mutating func swap(_ a: Int, _ b: Int) {
        let value = self[a]
        self[a] = self[b]
        self[b] = value
    }

    private mutating func sink(_ from: Int, _ end: Int) {
        var parent = from
        while 2 * parent + 1 < end {
            var child = 2 * parent + 1
            if child + 1 < end && self[child] < self[child + 1] { child += 1 }
            if self[parent] >= self[child] { return }
            swap(parent, child)
            parent = child
        }
    }

    /// The page at `index` in order, after `sort`.
    public func page(_ index: Int) -> UInt64 {
        precondition(index >= 0 && index < count)
        return self[index]
    }
}

/// Writes into the area from start to end.
@safe private struct DumpOutput {
    private let area: UnsafeMutableRawPointer
    let size: Int
    private(set) var at = 0

    @unsafe init(_ area: UnsafeMutableRawPointer, _ size: Int) {
        // Sound: only stored; the caller vouches for it.
        unsafe self.area = area
        self.size = size
    }

    /// The next `count` bytes, which the caller fills.
    mutating func take(_ count: Int) -> UnsafeMutableRawPointer {
        precondition(count >= 0 && count <= size - at)
        // Sound: inside the area, as the check says.
        let place = unsafe area + at
        at += count
        return unsafe place
    }

    mutating func word(_ value: UInt64) {
        // Sound: eight bytes of the area.
        unsafe take(8).storeBytes(of: value, as: UInt64.self)
    }

    mutating func half(_ value: UInt32) {
        // Sound: four bytes of the area.
        unsafe take(4).storeBytes(of: value, as: UInt32.self)
    }

    mutating func byte(_ value: UInt8) {
        // Sound: a byte of the area.
        unsafe take(1).storeBytes(of: value, as: UInt8.self)
    }

    mutating func zeros(to offset: Int) {
        while at < offset && at & 7 != 0 { byte(0) }
        while at < offset { word(0) }
    }
}

public enum DumpWriter {
    public static var headerSize: Int { 4096 }
    public static var panicCapacity: Int { 4096 }
    public static var version: UInt32 { 1 }
    /// Cut short, and a CPU did not stop.
    public static var cutShort: UInt32 { 1 }
    public static var missingCpu: UInt32 { 2 }

    /// Writes a dump into `size` bytes at `area`, which is aligned to a page. The end of the
    /// area is the working memory: two words for each page that can be saved. Nil when the
    /// area cannot hold even one page. Returns the dump's length.
    @unsafe public static func write<S: DumpSource>(
        into area: UnsafeMutableRawPointer, size: Int, _ header: DumpHeader, _ source: S
    ) -> (length: Int, isCutShort: Bool)? {
        var cpus = 0
        var threads = 0
        source.forEachCpu { _ in cpus += 1 }
        source.forEachThread { _ in threads += 1 }
        let fixed = headerSize + panicCapacity + cpus * DumpCpu.size + 4096
        // The threads get at most a quarter of what is left.
        threads = min(threads, max(size - fixed, 0) / 4 / DumpThread.size)
        // A page costs its bytes, a run of 16 at the worst, and two words of the choice.
        let capacity = (size - fixed - threads * DumpThread.size) / (4096 + 16 + 16)
        guard capacity > 0 else { return nil }

        let working = (size - capacity * 16) & ~7
        // Sound: the last words of the area, which the parts before the pages' end do not reach.
        var choice = unsafe PageChoice(slots: (area + working).bindMemory(to: UInt64.self, capacity: 2 * capacity),
                                       capacity: capacity)
        for number in 0..<DumpCategory.count {
            guard let category = DumpCategory(rawValue: UInt8(number)) else { continue }
            source.forEachPage(of: category) { page in
                if source.isReadable(page) { choice.add(page) }
            }
        }
        choice.sort()
        var runs = 0
        for index in 0..<choice.count where index == 0 || choice.page(index) != choice.page(index - 1) + 1 { runs += 1 }

        // Sound: the caller's area.
        var out = unsafe DumpOutput(area, size)
        // The text first, since the header says its length.
        // Sound: the panic's place, after the header's page.
        let panicLength = unsafe source.copyPanic(to: area + headerSize, capacity: panicCapacity)
        let cpusAt = headerSize + (panicLength + 7) & ~7
        let threadsAt = cpusAt + cpus * DumpCpu.size
        let runsAt = threadsAt + threads * DumpThread.size
        let pagesAt = (runsAt + runs * 16 + 4095) & ~4095
        let length = pagesAt + choice.count * 4096

        // "KANEDUMP".
        out.word(0x504d_5544_454e_414b)
        out.half(version)
        out.half(header.isa)
        out.half(4096)
        out.half((choice.isCutShort ? cutShort : 0) | (header.aCpuDidNotStop ? missingCpu : 0))
        for index in 0..<20 { out.byte(header.buildId[index]) }
        out.half(UInt32(cpus))
        out.word(header.root)
        out.word(header.directMapBase)
        for region in [header.map.direct, header.map.frameRecords, header.map.dynamic, header.map.image] as InlineArray<4, AddressMap.Region> {
            out.word(region.start)
            out.word(region.size)
        }
        out.word(UInt64(headerSize))
        out.word(UInt64(panicLength))
        out.half(header.panicCpu)
        out.half(UInt32(DumpCpu.size))
        out.word(UInt64(cpusAt))
        out.half(UInt32(threads))
        out.half(UInt32(DumpThread.size))
        out.word(UInt64(threadsAt))
        out.word(UInt64(runsAt))
        out.word(UInt64(runs))
        out.word(UInt64(pagesAt))
        out.word(UInt64(choice.count))
        out.word(UInt64(length))
        out.word(header.messages)
        out.word(header.messagesCapacity)
        out.word(header.messagesWritten)
        out.zeros(to: headerSize)

        // Sound: the text is there already.
        _ = unsafe out.take(panicLength)
        out.zeros(to: cpusAt)
        var written = 0
        source.forEachCpu { cpu in
            guard written < cpus else { return }
            written += 1
            out.half(cpu.id)
            out.half(cpu.flags)
            out.word(cpu.hardwareId)
            out.word(cpu.thread)
            out.word(cpu.pc)
            out.word(cpu.framePointer)
            out.word(cpu.stackPointer)
            for index in 0..<36 { out.word(cpu.frame[index]) }
        }
        out.zeros(to: threadsAt)
        written = 0
        source.forEachThread { thread in
            guard written < threads else { return }
            written += 1
            out.half(thread.id)
            for index in 0..<20 { out.byte(thread.name[index]) }
            out.half(thread.state)
            out.half(thread.cpu)
            out.word(thread.savedStackPointer)
            out.word(thread.stackLow)
            out.word(thread.stackHigh)
        }
        out.zeros(to: runsAt)
        var first = 0
        while first < choice.count {
            var next = first + 1
            while next < choice.count && choice.page(next) == choice.page(next - 1) + 1 { next += 1 }
            out.word(choice.page(first))
            out.word(UInt64(next - first))
            first = next
        }
        out.zeros(to: pagesAt)
        for index in 0..<choice.count {
            // Sound: a page's room in the area.
            unsafe source.copy(choice.page(index), to: out.take(4096))
        }
        return (length, choice.isCutShort)
    }

    /// Where the last panic's report starts in the message ring, as a count of bytes ever
    /// written, and how long it is. `byte` reads the byte of such a count. Nil when the ring
    /// holds none.
    public static func lastPanic(written: UInt64, capacity: UInt64, _ byte: (UInt64) -> UInt8)
        -> (start: UInt64, length: Int)? {
        let kept = min(written, capacity)
        let first = written - kept
        let marker: StaticString = "panic: "
        let length = UInt64(marker.utf8CodeUnitCount)
        guard kept >= length else { return nil }
        var at = written - length
        while true {
            var isHere = at == first || byte(at - 1) == 0x0a
            if isHere {
                for index in 0..<length {
                    // Sound: a StaticString's pointer is to that many bytes.
                    let expected = unsafe marker.utf8Start[Int(index)]
                    if byte(at + index) != expected { isHere = false }
                }
            }
            if isHere { return (at, Int(written - at)) }
            if at == first { return nil }
            at -= 1
        }
    }

    /// Where `bytes` of RAM for the dump can be taken from: conventional memory only, as
    /// high as there is, below the direct map's end and not below `lowLimit`, and in none of
    /// `excluding`. `map` is the EFI memory map's descriptors, `stride` bytes apart. Nil
    /// when there is no such piece.
    public static func chooseArea(map: Span<UInt8>, stride: Int, excluding: Span<MemoryExclusion>, lowLimit: UInt64,
                                  directSize: UInt64, bytes: UInt64) -> Address<Physical>? {
        guard stride >= 40, bytes > 0, bytes & 4095 == 0 else { return nil }
        let count = map.count / stride
        func word(_ offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for index in 0..<8 { value |= UInt64(map[offset + index]) << UInt64(8 * index) }
            return value
        }
        /// The start and end of a descriptor, and whether it is memory that may be taken.
        func descriptor(_ index: Int) -> (start: UInt64, end: UInt64, type: UInt32, isFree: Bool) {
            let offset = index * stride
            let type = UInt32(truncatingIfNeeded: word(offset))
            let start = word(offset + 8)
            let (size, isLong) = word(offset + 24).multipliedReportingOverflow(by: 4096)
            let (end, isPast) = start.addingReportingOverflow(size)
            // As `BootMemory`: special-purpose, non-volatile, read-only, and the runtime's.
            let isKept = word(offset + 32) & (0x4_0000 | 0x8000 | 0x2_0000 | 1 << 63) != 0
            return (start, isLong || isPast ? .max : end, type, type == 7 && !isKept)
        }
        var lowest = UInt64.max
        for index in 0..<count {
            let found = descriptor(index)
            switch found.type {
            case 1...7, 9, 10, 13: lowest = min(lowest, found.start)
            default: break
            }
        }
        guard lowest != .max else { return nil }
        let (sum, isPast) = (lowest & ~(1 << 30 - 1)).addingReportingOverflow(directSize)
        let limit = isPast ? UInt64.max : sum

        // `end` moves down past what is in the way, until what is below it fits.
        var end = limit & ~4095
        var highest: UInt64 = 0
        for index in 0..<count where descriptor(index).isFree { highest = max(highest, descriptor(index).end) }
        end = min(end, highest & ~4095)
        search: while end >= bytes && end - bytes >= lowLimit {
            let start = end - bytes
            // In the way: what is not free, and what is excluded.
            for index in 0..<count {
                let found = descriptor(index)
                if !found.isFree && found.start < end && found.end > start {
                    end = found.start & ~4095
                    continue search
                }
            }
            for index in excluding.indices where excluding[index].bytes > 0 {
                let from = excluding[index].start.rawValue
                let (to, isPast) = from.addingReportingOverflow(excluding[index].bytes)
                if from < end && (isPast ? .max : to) > start {
                    end = from & ~4095
                    continue search
                }
            }
            // And every page of it is in a free descriptor.
            var at = start
            while at < end {
                var next = at
                for index in 0..<count {
                    let found = descriptor(index)
                    if found.isFree && found.start <= at && found.end > next { next = found.end }
                }
                if next == at {
                    end = at & ~4095
                    continue search
                }
                at = next
            }
            return Address(start)
        }
        return nil
    }
}

// MARK: The kernel's side

#if hasFeature(Embedded)
/// What the boot found out, for a dump that may be written later.
public struct DumpSettings: Sendable {
    /// The area that was kept aside, and its size. 0: there is none.
    public var area: Address<Physical>
    public var size: UInt64
    /// The 20 bytes of the build ID, in the image.
    public var buildId: UInt64

    public init(area: Address<Physical>, size: UInt64, buildId: UInt64) {
        self.area = area
        self.size = size
        self.buildId = buildId
    }
}

private let settings = Late<DumpSettings>()

/// Once, when memory has started.
public func configureDump(_ made: DumpSettings) {
    do throws(Errno) { try settings.start(made) } catch { log("dump: \(error)") }
}

/// The byte at a count of bytes ever written. Only while the ring is kept.
func messageByte(_ at: UInt64, _ ring: (start: UInt64, capacity: UInt64, written: UInt64)) -> UInt8 {
    // Sound: inside the ring, which is in the image and stays. The capacity is a power of two.
    unsafe UnsafePointer<UInt8>(bitPattern: UInt(ring.start &+ (at & (ring.capacity - 1))))!.pointee
}

/// Whether the address is of RAM, mapped. It asks the page tables, and takes nothing that
/// is not in the address map.
func kernelAddressIsMapped(_ address: UInt64) -> Bool {
    let map = AddressMap.kernel
    let at = Address<KernelVirtual>(address)
    guard map.direct.contains(at) || map.frameRecords.contains(at) || map.dynamic.contains(at) || map.image.contains(at)
    else { return false }
    guard let found = KernelSpace.walker.lookUp(address, in: KernelTables()) else { return false }
    return found.type == .normal
}

/// A word of the kernel's memory, or nil where there is none to read.
func readKernelWord(_ address: UInt64) -> UInt64? {
    guard address & 7 == 0, kernelAddressIsMapped(address) else { return nil }
    // Sound: mapped, and RAM: the tables just said so.
    return unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
}

/// Whether the direct map shows the physical page.
private func directMapShows(_ page: UInt64) -> Bool {
    let base = directMapBase.rawValue
    guard page < 1 << 52, page * 4096 >= base, page * 4096 - base < AddressMap.kernel.direct.size else { return false }
    return kernelAddressIsMapped(AddressMap.kernel.direct.start + (page * 4096 - base))
}

/// Calls `body` for each page of 4 KiB that is mapped in the region, with its address and
/// its page number.
private func forEachMappedPage(_ region: AddressMap.Region, _ body: (UInt64, UInt64) -> Void) {
    let walker = KernelSpace.walker
    var at = region.start
    while true {
        let found = walker.find(at, in: KernelTables())
        let span = walker.layout.span(at: found.level)
        if case .leaf(let physical, _, _) = walker.layout.decode(found.slot.entry, level: found.level) {
            var offset = at & (span - 1)
            while offset < span {
                body((at & ~(span - 1)) + offset, (physical.rawValue + offset) >> 12)
                offset += 4096
            }
        }
        let next = (at & ~(span - 1)) &+ span
        if next == 0 || next > region.last { return }
        at = next
    }
}

/// Calls `body` with each frame that has a record, and what the record says.
func forEachFrame(_ body: (Address<Physical>, FrameState) -> Void) {
    let records = AddressMap.kernel.frameRecords
    let table = frameTable
    forEachMappedPage(records) { address, _ in
        let first = UInt32(truncatingIfNeeded: (address - records.start) / 32)
        for frame in first..<first &+ 128 { body(table.address(frame), table.state(frame)) }
    }
}

private func forEachTable(_ table: Address<Physical>, level: Int, from: Int, _ body: (UInt64) -> Void) {
    guard directMapShows(table.rawValue >> 12) else { return }
    body(table.rawValue >> 12)
    guard level > 0 else { return }
    let layout = KernelSpace.walker.layout
    for index in from..<512 {
        if case .table(let below) = layout.decode(KernelTables().slot(table, index).entry, level: level) {
            forEachTable(below, level: level - 1, from: 0, body)
        }
    }
}

private struct KernelDumpSource: DumpSource {
    let missing: CpuSet
    let ring: (start: UInt64, capacity: UInt64, written: UInt64)

    private func forEachPage(at start: UInt64, to end: UInt64, _ body: (UInt64) -> Void) {
        var at = start & ~4095
        while at < end {
            if let found = KernelSpace.walker.lookUp(at, in: KernelTables()) { body(found.physical.rawValue >> 12) }
            at += 4096
        }
    }

    func forEachPage(of category: DumpCategory, _ body: (UInt64) -> Void) {
        switch category {
        case .messages:
            forEachPage(at: ring.start, to: ring.start + ring.capacity, body)
        case .imageData:
            // The messages, CPU 0's area and its stacks are in here too.
            forEachPage(at: KernelImage.current.dataStart, to: KernelImage.current.end, body)
        case .cpuAreas:
            forEachFrame { address, state in if state == .kernel(.cpuArea) { body(address.rawValue >> 12) } }
        case .stacks:
            forEachFrame { address, state in if state == .kernel(.stack) { body(address.rawValue >> 12) } }
        case .pageTables:
            let walker = KernelSpace.walker
            // arm64's root is of the kernel's half alone.
            #if arch(arm64)
            let from = 0
            #else
            let from = 256
            #endif
            forEachTable(walker.root, level: walker.layout.topLevel, from: from, body)
        case .frameRecords:
            forEachMappedPage(AddressMap.kernel.frameRecords) { _, page in body(page) }
        case .zones:
            forEachFrame { address, state in
                switch state {
                case .slab, .kernel(.slab): body(address.rawValue >> 12)
                default: break
                }
            }
        }
    }

    func isReadable(_ page: UInt64) -> Bool { directMapShows(page) }

    func copy(_ page: UInt64, to: UnsafeMutableRawPointer) {
        // Sound: `isReadable` found the page mapped, and `to` has room for it.
        unsafe to.copyMemory(from: UnsafeRawPointer(bitPattern: UInt(directMapped(Address(page * 4096)).rawValue))!,
                             byteCount: 4096)
    }

    func forEachCpu(_ body: (DumpCpu) -> Void) {
        let me = cpuHint()
        let done = stoppedCpus
        for id in 0..<UInt32(machineCpuCount) {
            var cpu = DumpCpu()
            cpu.id = id
            if platform.isStarted, let hardware = platform.value.hardwareId(ofCpu: Int(id)) { cpu.hardwareId = hardware.rawValue }
            if id == panickedCpu { cpu.flags |= DumpCpu.panicked }
            if missing.contains(id) { cpu.flags |= DumpCpu.didNotStop }
            if id != me && !done.contains(id) {
                if !isRunning(id) { cpu.flags |= DumpCpu.notStarted }
            } else {
                if id != me { cpu.flags |= DumpCpu.stopped }
                cpu.thread = threadOfStopped(id)
                // Sound: the frame stays while its CPU stands.
                if let frame = unsafe UnsafePointer<TrapFrame>(bitPattern: stoppedFrame(of: id)) {
                    // Sound: the same.
                    let found = unsafe frame.pointee
                    cpu.pc = found.programCounter
                    cpu.framePointer = found.framePointer
                    cpu.stackPointer = found.stackPointer
                    withUnsafeMutableBytes(of: &cpu.frame) { to in
                        // Sound: a trap frame is no larger than the 36 words.
                        unsafe to.copyMemory(from: UnsafeRawBufferPointer(start: UnsafeRawPointer(frame),
                                                                          count: MemoryLayout<TrapFrame>.size))
                    }
                }
            }
            body(cpu)
        }
    }

    func forEachThread(_ body: (DumpThread) -> Void) { forEachDumpThread(body) }

    func copyPanic(to: UnsafeMutableRawPointer, capacity: Int) -> Int {
        guard let found = DumpWriter.lastPanic(written: ring.written, capacity: ring.capacity, { messageByte($0, ring) })
        else { return 0 }
        let length = min(found.length, capacity)
        for index in 0..<length {
            // Sound: `capacity` bytes are the caller's.
            unsafe to.storeBytes(of: messageByte(found.start + UInt64(index), ring), toByteOffset: index, as: UInt8.self)
        }
        return length
    }
}

extension trap_frame {
    var stackPointer: UInt64 {
        #if arch(x86_64)
        rsp
        #else
        sp
        #endif
    }
}

/// Writes the dump into the area, when the boot kept one, and says where it is, for `./kb`.
/// The other CPUs are stopped. It takes no lock and allocates nothing.
func writeDump(missing: CpuSet) {
    guard settings.isStarted else { return }
    let ring = Console.messagePlace
    let made = settings.value
    guard made.size > 0 else { return }
    var buildId = InlineArray<20, UInt8>(repeating: 0)
    for index in 0..<20 {
        // Sound: the 20 bytes of the note in the image.
        buildId[index] = unsafe UnsafePointer<UInt8>(bitPattern: UInt(made.buildId) + UInt(index))!.pointee
    }
    #if arch(x86_64)
    let isa: UInt32 = 1
    #elseif arch(arm64)
    let isa: UInt32 = 2
    #elseif arch(riscv64)
    let isa: UInt32 = 3
    #endif
    let header = DumpHeader(isa: isa, buildId: buildId, root: KernelSpace.walker.root.rawValue,
                            directMapBase: directMapBase.rawValue, map: AddressMap.kernel, panicCpu: cpuHint(),
                            aCpuDidNotStop: !missing.isEmpty, messages: ring.start, messagesCapacity: ring.capacity,
                            messagesWritten: ring.written)
    // Sound: the area was kept out of the memory that is given out, and the direct map has it.
    let area = unsafe UnsafeMutableRawPointer(bitPattern: UInt(directMapped(made.area).rawValue))!
    var line = ConsoleLine()
    // Sound: the area, of that size.
    if let done = unsafe DumpWriter.write(into: area, size: Int(made.size), header,
                                          KernelDumpSource(missing: missing, ring: ring)) {
        line.add("KaneBSD: dump at ")
        line.add(hex: made.area.rawValue)
        line.add(", ")
        line.add(decimal: UInt64(done.length))
        line.add(done.isCutShort ? " bytes, cut short\n" : " bytes\n")
    } else {
        line.add("KaneBSD: no dump: the area is too small\n")
    }
    line.write()
}
#endif
