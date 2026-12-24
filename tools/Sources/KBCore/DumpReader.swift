// SPDX-License-Identifier: BSD-2-Clause

// Reads the crash dump that core/Dump.swift writes. The file may be damaged or cut short:
// every offset and count in it is checked, and what cannot be read is said and left out.

/// Why a file is no dump that can be read.
public struct DumpError: Error, Equatable {
    public var message: String
}

public struct Dump: Sendable {
    public struct Cpu: Sendable, Equatable {
        public var id: UInt32
        public var flags: UInt32
        public var hardwareId: UInt64
        public var thread: UInt64
        public var pc: UInt64
        public var framePointer: UInt64
        public var stackPointer: UInt64
        /// The trap frame's words.
        public var frame: [UInt64]

        public var hasPanicked: Bool { flags & 1 != 0 }
        public var isStopped: Bool { flags & 2 != 0 }
        public var didNotStop: Bool { flags & 4 != 0 }
        public var isNotStarted: Bool { flags & 8 != 0 }
    }

    public struct Thread: Sendable, Equatable {
        public var id: UInt32
        public var name: String
        public var state: UInt32
        /// Nil: on none.
        public var cpu: UInt32?
        public var savedStackPointer: UInt64
        public var stackLow: UInt64
        public var stackHigh: UInt64
    }

    private let bytes: [UInt8]
    public private(set) var isa: ISA = .amd64
    public private(set) var buildId: [UInt8] = []
    public private(set) var panicCpu: UInt32 = 0
    public private(set) var panic = ""
    public private(set) var cpus: [Cpu] = []
    public private(set) var threads: [Thread] = []
    public private(set) var isCutShort = false
    public private(set) var aCpuDidNotStop = false
    /// What is wrong with the file.
    public private(set) var problems: [String] = []
    public private(set) var pageCount: UInt64 = 0

    private var root: UInt64 = 0
    private var messages: (address: UInt64, capacity: UInt64, written: UInt64) = (0, 0, 0)
    /// Runs of pages, sorted, with where each one's pages start in the file.
    private var runs: [(first: UInt64, count: UInt64, offset: UInt64)] = []

    public init(_ bytes: [UInt8]) throws(DumpError) {
        self.bytes = bytes
        guard bytes.count >= 240 else { throw DumpError(message: "the file is too short to be a dump: \(bytes.count) bytes") }
        guard Array(bytes[0..<8]) == Array("KANEDUMP".utf8) else { throw DumpError(message: "the file is not a dump") }
        // The header is whole, as the length above says.
        func word(_ at: Int) -> UInt64 { little(at, 8) }
        func half(_ at: Int) -> UInt32 { UInt32(truncatingIfNeeded: little(at, 4)) }
        guard half(8) == 1 else { throw DumpError(message: "the dump has version \(half(8)), and only 1 is known") }
        switch half(12) {
        case 1: isa = .amd64
        case 2: isa = .arm64
        case 3: isa = .riscv64
        default: throw DumpError(message: "the dump is of no known ISA: \(half(12))")
        }
        guard half(16) == 4096 else { throw DumpError(message: "the dump has pages of \(half(16)) bytes") }
        isCutShort = half(20) & 1 != 0
        aCpuDidNotStop = half(20) & 2 != 0
        buildId = Array(bytes[24..<44])
        root = word(48)
        panicCpu = half(144)
        pageCount = word(200)
        messages = (word(216), word(224), word(232))
        let total = word(208)
        if total > UInt64(bytes.count) {
            problems.append("the file is cut short: it has \(bytes.count) of \(total) bytes")
        }

        if let text = slice(word(128), word(136)) {
            panic = String(decoding: text, as: UTF8.self)
        } else {
            problems.append("the panic's text is not in the file")
        }
        readCpus(count: half(44), size: half(148), at: word(152))
        readThreads(count: half(160), size: half(164), at: word(168))
        readRuns(at: word(176), count: word(184), pages: word(192))
    }

    /// `count` bytes from `at`, or nil when the file does not have them.
    private func slice(_ at: UInt64, _ count: UInt64) -> ArraySlice<UInt8>? {
        let (end, isPast) = at.addingReportingOverflow(count)
        guard !isPast, end <= UInt64(bytes.count) else { return nil }
        return bytes[Int(at)..<Int(end)]
    }

    /// A number at an offset that the caller has checked.
    private func little(_ at: Int, _ size: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<size { value |= UInt64(bytes[at + index]) << UInt64(8 * index) }
        return value
    }

    private mutating func readCpus(count: UInt32, size: UInt32, at: UInt64) {
        guard count <= 256, size >= 336, size <= 4096, slice(at, UInt64(count) * UInt64(size)) != nil else {
            return problems.append("the table of CPUs is damaged or not in the file")
        }
        for index in 0..<Int(count) {
            let start = Int(at) + index * Int(size)
            cpus.append(Cpu(id: UInt32(little(start, 4)), flags: UInt32(little(start + 4, 4)),
                            hardwareId: little(start + 8, 8), thread: little(start + 16, 8), pc: little(start + 24, 8),
                            framePointer: little(start + 32, 8), stackPointer: little(start + 40, 8),
                            frame: (0..<36).map { little(start + 48 + 8 * $0, 8) }))
        }
    }

    private mutating func readThreads(count: UInt32, size: UInt32, at: UInt64) {
        guard size >= 56, size <= 4096, slice(at, UInt64(count) * UInt64(size)) != nil else {
            return problems.append("the table of threads is damaged or not in the file")
        }
        for index in 0..<Int(count) {
            let start = Int(at) + index * Int(size)
            let name = bytes[(start + 4)..<(start + 24)].prefix { $0 != 0 }
            let cpu = UInt32(little(start + 28, 4))
            threads.append(Thread(id: UInt32(little(start, 4)), name: String(decoding: name, as: UTF8.self),
                                  state: UInt32(little(start + 24, 4)), cpu: cpu == .max ? nil : cpu,
                                  savedStackPointer: little(start + 32, 8), stackLow: little(start + 40, 8),
                                  stackHigh: little(start + 48, 8)))
        }
    }

    private mutating func readRuns(at: UInt64, count: UInt64, pages: UInt64) {
        guard count <= UInt64(bytes.count) / 16, slice(at, count * 16) != nil else {
            return problems.append("the table of runs is damaged or not in the file: no memory can be read")
        }
        var found: [(first: UInt64, count: UInt64, offset: UInt64)] = []
        var after: UInt64 = 0
        var offset = pages
        for index in 0..<Int(count) {
            let first = little(Int(at) + 16 * index, 8)
            let length = little(Int(at) + 16 * index + 8, 8)
            let (end, isPast) = first.addingReportingOverflow(length)
            let (size, isLong) = length.multipliedReportingOverflow(by: 4096)
            let (next, isBeyond) = offset.addingReportingOverflow(size)
            guard length > 0, !isPast, !isLong, !isBeyond, first >= after, end <= 1 << 52 else {
                return problems.append("the table of runs is damaged: no memory can be read")
            }
            found.append((first, length, offset))
            after = end
            offset = next
        }
        runs = found
    }

    // MARK: Memory

    /// Eight bytes of physical memory, aligned. Nil when the dump does not hold them.
    public func physicalWord(_ address: UInt64) -> UInt64? {
        guard address & 7 == 0 else { return nil }
        let page = address >> 12
        var low = 0, high = runs.count
        while low < high {
            let middle = (low + high) / 2
            if runs[middle].first + runs[middle].count <= page { low = middle + 1 } else { high = middle }
        }
        guard low < runs.count, page >= runs[low].first else { return nil }
        let (at, isPast) = runs[low].offset.addingReportingOverflow((page - runs[low].first) * 4096 + (address & 4095))
        guard !isPast, slice(at, 8) != nil else { return nil }
        return little(Int(at), 8)
    }

    /// Where the kernel's page tables say that a virtual address is.
    public func physical(of address: UInt64) -> UInt64? {
        var table = root
        var level = isa == .riscv64 ? 2 : 3
        while level >= 0 {
            let index = address >> UInt64(12 + 9 * level) & 511
            guard table < 1 << 56, let entry = physicalWord((table & ~7) + index * 8), entry & 1 != 0 else { return nil }
            let span: UInt64 = 4096 << UInt64(9 * level)
            let frame: UInt64
            let isTable: Bool
            switch isa {
            case .amd64:
                frame = entry & 0x000f_ffff_ffff_f000
                isTable = level > 0 && (level == 3 || entry & 0x80 == 0)
            case .arm64:
                frame = entry & 0x0000_ffff_ffff_f000
                isTable = level > 0 && entry & 2 != 0
                if level == 0 && entry & 2 == 0 || level == 3 && entry & 2 == 0 { return nil }
            case .riscv64:
                frame = (entry >> 10 & (1 << 44 - 1)) << 12
                isTable = entry & 0xe == 0
                if isTable && level == 0 { return nil }
            }
            if !isTable { return frame & ~(span - 1) | address & (span - 1) }
            table = frame
            level -= 1
        }
        return nil
    }

    public func word(at address: UInt64) -> UInt64? {
        guard address & 7 == 0 else { return nil }
        return physical(of: address).flatMap { physicalWord($0) }
    }

    /// The message buffer, oldest first. Where a part is not in the dump, "?" is written.
    public var messageText: String {
        let (start, capacity, written) = messages
        guard capacity > 0, capacity <= 1 << 24, capacity & (capacity - 1) == 0 else { return "" }
        var text: [UInt8] = []
        var at = written - min(written, capacity)
        var found: (address: UInt64, word: UInt64?) = (.max, nil)
        while at < written {
            let address = start &+ (at & (capacity - 1))
            if found.address != address & ~7 { found = (address & ~7, word(at: address & ~7)) }
            text.append(found.word.map { UInt8(truncatingIfNeeded: $0 >> (8 * (address & 7))) } ?? 0x3f)
            at += 1
        }
        return String(decoding: text, as: UTF8.self)
    }

    // MARK: Backtraces

    /// One place of a backtrace: `address` is shown, and `lookUp` is what names it.
    public struct Place: Sendable, Equatable {
        public var address: UInt64
        public var lookUp: UInt64
    }

    /// The places that the frame pointers lead to, at most 64.
    private func walk(from framePointer: UInt64) -> [Place] {
        var places: [Place] = []
        var seen: Set<UInt64> = []
        var frame = framePointer
        while places.count < 64 && frame != 0 && frame & 7 == 0 && seen.insert(frame).inserted {
            // A frame record of riscv64 is below the frame pointer, and elsewhere at it.
            let record = isa == .riscv64 ? frame &- 16 : frame
            guard let next = word(at: record), let address = word(at: record &+ 8), address != 0 else { break }
            places.append(Place(address: address, lookUp: address &- 1))
            frame = next
        }
        return places
    }

    public func backtrace(of cpu: Cpu) -> [Place] {
        let first = cpu.pc == 0 ? [] : [Place(address: cpu.pc, lookUp: cpu.pc)]
        return first + walk(from: cpu.framePointer)
    }

    /// Of a thread that no CPU runs: what `context_switch` pushed (arch/<isa>/switch.S). A
    /// running one has the backtrace of its CPU.
    public func backtrace(of thread: Thread) -> [Place] {
        if let number = thread.cpu, let cpu = cpus.first(where: { $0.id == number }) { return backtrace(of: cpu) }
        let sp = thread.savedStackPointer
        let (framePointerAt, pcAt): (UInt64, UInt64) = switch isa {
        case .amd64: (40, 48)
        case .arm64: (0, 8)
        case .riscv64: (8, 0)
        }
        guard let pc = word(at: sp &+ pcAt), let frame = word(at: sp &+ framePointerAt), pc != 0 else { return [] }
        return [Place(address: pc, lookUp: pc &- 1)] + walk(from: frame)
    }

    // MARK: The report

    /// Every address that `report` names.
    public var addresses: [UInt64] {
        var all = panic.split(separator: "\n").compactMap { Self.address($0).map { $0 &- 1 } }
        for cpu in cpus { all += backtrace(of: cpu).map(\.lookUp) }
        for thread in threads { all += backtrace(of: thread).map(\.lookUp) }
        return Set(all).sorted()
    }

    /// The return address on a line of the panic's backtrace.
    private static func address(_ line: Substring) -> UInt64? {
        line.hasPrefix("    0x") ? UInt64(line.dropFirst(6), radix: 16) : nil
    }

    /// What `./kb dump` prints. `names` has, for an address of `addresses`, the function and
    /// those that it was inlined into.
    public func report(names: [UInt64: [String]]) -> String {
        func line(_ address: UInt64, _ lookUp: UInt64) -> String {
            let text = "    0x" + String(address, radix: 16)
            guard let found = names[lookUp], !found.isEmpty else { return text }
            return "\(text)  \(found.joined(separator: "\n                        inlined into "))"
        }
        var out = ["crash dump of \(isa.rawValue), \(pageCount) pages of memory\(isCutShort ? ", cut short" : "")"]
        out += problems.map { "damaged: \($0)" }
        if aCpuDidNotStop { out.append("a CPU did not stop: what it was changing may be saved half done") }
        out.append("== panic, on CPU \(panicCpu)")
        for text in panic.split(separator: "\n") {
            if let address = Self.address(text) { out.append(line(address, address &- 1)) } else { out.append(String(text)) }
        }
        for cpu in cpus {
            let state = cpu.hasPanicked ? "panicked" : cpu.didNotStop ? "did not stop"
                : cpu.isStopped ? "stopped" : cpu.isNotStarted ? "not started" : "running"
            out.append("== CPU \(cpu.id), hardware id \(cpu.hardwareId): \(state)")
            out += backtrace(of: cpu).map { line($0.address, $0.lookUp) }
        }
        out.append("== \(threads.count) threads")
        for thread in threads {
            out.append("== thread \(thread.id) \(thread.name), state \(thread.state)\(thread.cpu.map { ", on CPU \($0)" } ?? "")")
            out += backtrace(of: thread).map { line($0.address, $0.lookUp) }
        }
        out.append("== messages")
        out.append(messageText)
        return out.joined(separator: "\n")
    }
}

/// The line that says where the kernel left a dump.
public struct DumpPlace: Equatable, Sendable {
    public var address: UInt64
    public var size: UInt64

    /// Nil while the console has no such line, whole.
    public init?(console: String) {
        let marker = "KaneBSD: dump at 0x"
        for line in console.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        where line.hasPrefix(marker) {
            let words = line.dropFirst(marker.count).split(separator: " ")
            guard words.count >= 3, let address = UInt64(words[0].dropLast(), radix: 16), let size = UInt64(words[1]),
                  words[2].hasPrefix("bytes") else { continue }
            self.address = address
            self.size = size
            return
        }
        return nil
    }

    /// The console's line that there is none.
    public static let none = "KaneBSD: no dump"
}

/// A section of a 64-bit little-endian ELF file: where it is linked, and its bytes. Nil when
/// there is none, or the file is damaged.
public func elfSection(_ name: String, in bytes: [UInt8]) -> (address: UInt64, contents: ArraySlice<UInt8>)? {
    func number(_ at: UInt64, _ size: Int) -> UInt64? {
        guard at <= UInt64(bytes.count), UInt64(size) <= UInt64(bytes.count) - at else { return nil }
        var value: UInt64 = 0
        for index in 0..<size { value |= UInt64(bytes[Int(at) + index]) << UInt64(8 * index) }
        return value
    }
    guard bytes.count >= 64, Array(bytes[0..<4]) == [0x7f, 0x45, 0x4c, 0x46], bytes[4] == 2, bytes[5] == 1,
          let table = number(0x28, 8), let size = number(0x3a, 2), let count = number(0x3c, 2),
          let strings = number(0x3e, 2), size >= 64, table <= UInt64(bytes.count), strings < count else { return nil }
    guard let names = number(table + strings * size + 0x18, 8), names <= UInt64(bytes.count) else { return nil }
    for index in 0..<count {
        let header = table + index * size
        guard let nameAt = number(header, 4), let address = number(header + 0x10, 8),
              let offset = number(header + 0x18, 8), let length = number(header + 0x20, 8) else { return nil }
        let start = names + nameAt
        guard start < UInt64(bytes.count),
              String(decoding: bytes[Int(start)...].prefix { $0 != 0 }, as: UTF8.self) == name else { continue }
        guard offset <= UInt64(bytes.count), length <= UInt64(bytes.count) - offset else { return nil }
        return (address, bytes[Int(offset)..<Int(offset + length)])
    }
    return nil
}

/// The 20 bytes of the kernel's build ID, from its note.
public func buildId(ofElf bytes: [UInt8]) -> [UInt8]? {
    guard let note = elfSection(".note.gnu.build-id", in: bytes)?.contents, note.count >= 36 else { return nil }
    return Array(note.dropFirst(16).prefix(20))
}
