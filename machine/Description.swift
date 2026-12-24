// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The neutral form that both parsers write, with references that are not resolved yet, and
// what they share. A parser runs twice: a first description only counts, and the second has
// tables of that size.

public enum FaultKind: Equatable, BitwiseCopyable {
    /// An edge to something that is not there. The block cannot start.
    case danglingReference
    /// Blocks that wait for each other. None of them can start.
    case cycle
    /// Two memory ranges that overlap, where neither block is on the other.
    case overlap
    /// The same CPU twice. The second is left out.
    case duplicateCpu
    /// The first node of the number counts.
    case duplicatePhandle
    /// A register or address that cannot be read or does not fit.
    case badRegister
    case badInterrupt
    case badProperty
    case badTable
    case badChecksum
    /// More than the limits: the rest is left out.
    case limit
    case badDeviceTree
    case badAcpi
    case badConsole
    case bootCpuMissing
    case noInterruptController
    case noTimer

    /// Whether the machine cannot run.
    public var isFatal: Bool { self == .bootCpuMissing || self == .noInterruptController || self == .noTimer }

    public var text: StaticString {
        switch self {
        case .danglingReference: "reference to nothing"
        case .cycle: "cycle"
        case .overlap: "overlapping registers"
        case .duplicateCpu: "cpu twice"
        case .duplicatePhandle: "phandle twice"
        case .badRegister: "bad registers"
        case .badInterrupt: "bad interrupts"
        case .badProperty: "bad property"
        case .badTable: "bad table"
        case .badChecksum: "bad checksum"
        case .limit: "too much"
        case .badDeviceTree: "devicetree refused"
        case .badAcpi: "ACPI refused"
        case .badConsole: "console setting not understood"
        case .bootCpuMissing: "boot cpu not described"
        case .noInterruptController: "no interrupt controller"
        case .noTimer: "no timer"
        }
    }
}

public struct Fault: BitwiseCopyable {
    public let kind: FaultKind
    public var block: BlockId?
    public var other: BlockId?
    public var source: SourceReference
    public var detail: UInt64
}

/// All faults, as many as are kept.
public struct FaultList: ~Copyable {
    public static var limit: Int { 256 }
    private var table: Table<Fault>
    public private(set) var dropped = 0
    public private(set) var isFatal = false

    init(capacity: Int) throws(Errno) { table = try Table(capacity: capacity) }

    public var count: Int { table.count }
    public subscript(index: Int) -> Fault {
        get { table[index] }
        set { table[index] = newValue }
    }

    mutating func add(_ fault: Fault) {
        if fault.kind.isFatal { isFatal = true }
        do throws(Errno) { try table.append(fault) } catch { dropped &+= 1 }
    }

    mutating func add(_ kind: FaultKind, block: BlockId? = nil, other: BlockId? = nil, source: SourceReference = .loader,
                      detail: UInt64 = 0) {
        add(Fault(kind: kind, block: block, other: other, source: source, detail: detail))
    }

    public borrowing func contains(_ kind: FaultKind) -> Bool {
        for index in 0..<table.count where table[index].kind == kind { return true }
        return false
    }
}

/// What an edge of a description points at.
enum Reference: BitwiseCopyable {
    /// A block of the description.
    case block(UInt16)
    case phandle(UInt32)
    /// ACPI's global number of an interrupt line: its controller is found by it.
    case line(UInt32)
    /// The one peer that starts CPUs.
    case peer
}

struct DescribedEdge: BitwiseCopyable {
    var kind: EdgeKind
    var target: Reference
    var index: UInt16
    var name: NameId
}

struct DescribedBlock: BitwiseCopyable {
    var kind: BlockKind
    var firstRange: UInt16, rangeCount: UInt8
    var firstEdge: UInt16, edgeCount: UInt16
    var isDisabled: Bool
    var isWrong: Bool
    var source: SourceReference
    var name: NameId
}

struct Phandle: BitwiseCopyable {
    var value: UInt32
    var block: UInt16
}

/// How much a description may hold.
enum Limits {
    static var blocks: Int { 4096 }
    static var edges: Int { 16384 }
    static var ranges: Int { 8192 }
    static var rangesPerBlock: Int { 255 }
    static var names: Int { 65535 }
    static var nonMaskable: Int { 64 }
}

/// How many of each a parser found.
struct Sizes {
    var blocks = 0, edges = 0, ranges = 0, names = 0, phandles = 0
}

struct Description: ~Copyable {
    /// Only counts: the tables are empty.
    let isCounting: Bool
    var blocks: Table<DescribedBlock>
    var edges: Table<DescribedEdge>
    var ranges: Table<NamedRange>
    var names: Table<Name>
    /// Sorted by value, each value once.
    var phandles: Table<Phandle>
    var nonMaskable: Table<NonMaskable>
    var faults: FaultList
    var sizes = Sizes()
    /// The block that the last `addBlock` made, to which ranges and edges go.
    var current: Int?
    var console: Int?
    /// ACPI's controller of the global lines on arm64.
    var distributor: Int?
    var clocks = Clocks()
    var legacyLines = Description.identity()
    var hasLegacyControllers = false
    var unread = UnreadProperties()
    var identity = MachineIdentity()
    private var isCut = false

    static func identity() -> InlineArray<16, LegacyLine> {
        InlineArray { LegacyLine(number: UInt32($0), trigger: .edgeRising) }
    }

    /// For the first pass.
    init() throws(Errno) { try self.init(isCounting: true, Sizes(), nonMaskable: 0, faults: 0) }

    init(_ sizes: Sizes) throws(Errno) {
        try self.init(isCounting: false, sizes, nonMaskable: Limits.nonMaskable, faults: FaultList.limit)
    }

    private init(isCounting: Bool, _ sizes: Sizes, nonMaskable: Int, faults: Int) throws(Errno) {
        // All made first: the compiler cannot undo a struct that is partly made.
        let blocks = try Table<DescribedBlock>(capacity: sizes.blocks)
        let edges = try Table<DescribedEdge>(capacity: sizes.edges)
        let ranges = try Table<NamedRange>(capacity: sizes.ranges)
        let names = try Table<Name>(capacity: sizes.names)
        let phandles = try Table<Phandle>(capacity: sizes.phandles)
        let others = try Table<NonMaskable>(capacity: nonMaskable)
        let list = try FaultList(capacity: faults)
        self.isCounting = isCounting
        self.blocks = blocks
        self.edges = edges
        self.ranges = ranges
        self.names = names
        self.phandles = phandles
        self.nonMaskable = others
        self.faults = list
    }

    mutating func fault(_ kind: FaultKind, block: Int? = nil, source: SourceReference = .loader, detail: UInt64 = 0) {
        faults.add(kind, block: block.map { BlockId(UInt16(truncatingIfNeeded: $0)) }, source: source, detail: detail)
    }

    /// One fault for all that is over the limits.
    private mutating func cut(_ source: SourceReference) {
        if !isCut { fault(.limit, source: source) }
        isCut = true
    }

    /// Nil when there are too many, and what is added to it next is then dropped.
    @discardableResult
    mutating func addBlock(_ kind: BlockKind, name: Name, source: SourceReference, isDisabled: Bool = false) -> Int? {
        current = nil
        guard sizes.blocks < Limits.blocks else {
            cut(source)
            return nil
        }
        let id = addName(name)
        let block = DescribedBlock(kind: kind, firstRange: UInt16(sizes.ranges), rangeCount: 0,
                                   firstEdge: UInt16(sizes.edges), edgeCount: 0, isDisabled: isDisabled, isWrong: false,
                                   source: source, name: id)
        if !isCounting {
            do throws(Errno) { try blocks.append(block) } catch {
                cut(source)
                return nil
            }
        }
        current = sizes.blocks
        sizes.blocks += 1
        return current
    }

    mutating func addName(_ name: Name) -> NameId {
        guard name.count > 0, sizes.names < Limits.names else { return .none }
        if !isCounting {
            // The names of ranges and interrupts are few, and repeat: those seen early are
            // used again.
            for index in 0..<min(names.count, 64) where names[index].matches(name) { return NameId(UInt16(index + 1)) }
            do throws(Errno) { try names.append(name) } catch { return .none }
            sizes.names += 1
            return NameId(UInt16(names.count))
        }
        sizes.names += 1
        return NameId(UInt16(sizes.names))
    }

    mutating func addRange(_ range: RegisterRange, name: Name = Name()) {
        guard let current else { return }
        // Counted as a full block would have it, so that the second pass never needs more.
        guard sizes.ranges < Limits.ranges, isCounting || Int(blocks[current].rangeCount) < Limits.rangesPerBlock else {
            return cut(.loader)
        }
        let named = NamedRange(range: range, name: addName(name))
        if !isCounting {
            do throws(Errno) { try ranges.append(named) } catch { return cut(.loader) }
            blocks[current].rangeCount += 1
        }
        sizes.ranges += 1
    }

    mutating func addEdge(_ kind: EdgeKind, _ target: Reference, index: Int = 0, name: Name = Name()) {
        guard let current else { return }
        guard sizes.edges < Limits.edges else { return cut(.loader) }
        let edge = DescribedEdge(kind: kind, target: target, index: UInt16(truncatingIfNeeded: index), name: addName(name))
        if !isCounting {
            do throws(Errno) { try edges.append(edge) } catch { return cut(.loader) }
            blocks[current].edgeCount += 1
        }
        sizes.edges += 1
    }

    /// Marks the current block as described wrongly, and says how.
    mutating func wrong(_ kind: FaultKind, detail: UInt64 = 0) {
        guard let current, !isCounting else { return }
        blocks[current].isWrong = true
        fault(kind, block: current, source: blocks[current].source, detail: detail)
    }

    /// The block whose first range starts at `address`, in memory or in ports.
    borrowing func uart(at address: UInt64, isPorts: Bool) -> Int? {
        for place in 0..<blocks.count {
            let block = blocks[place]
            guard case .uart = block.kind, block.rangeCount > 0 else { continue }
            switch ranges[Int(block.firstRange)].range {
            case .memory(let memory) where !isPorts && memory.base.rawValue == address: return place
            case .ports(let port, _) where isPorts && UInt64(port) == address: return place
            default: continue
            }
        }
        return nil
    }
}

// MARK: The loader's console setting

/// `hw.uart.console`, as uart(4) reads it: "io:0x3f8,br:115200", "mm:0x9000000,rs:2,rw:4,dt:pl011".
struct ConsoleSetting {
    var address: UInt64 = 0
    var isPorts = false
    var stride: UInt8 = 1
    var width: UInt8 = 1
    var isPl011 = false

    var kind: UartKind { isPl011 ? .pl011 : .ns16550(stride: stride, width: width) }

    /// Nil when it names no port and no memory.
    init?(_ text: RawSpan) {
        var hasAddress = false
        var start = 0
        while start < text.byteCount {
            var end = start
            while end < text.byteCount, text.byte(end) != 0x2c { end += 1 }
            var colon = start
            while colon < end, text.byte(colon) != 0x3a, text.byte(colon) != 0x3d { colon += 1 }
            if colon < end, let tag = text.part(start, colon - start), let value = text.part(colon + 1, end - colon - 1) {
                if tag.matches("io") || tag.matches("mm") {
                    guard let number = value.number() else { return nil }
                    address = number
                    isPorts = tag.matches("io")
                    hasAddress = true
                } else if tag.matches("rs") {
                    if let shift = value.number(), shift <= 6 { stride = 1 << shift }
                } else if tag.matches("rw") {
                    if let number = value.number(), number == 1 || number == 2 || number == 4 || number == 8 {
                        width = UInt8(number)
                    }
                } else if tag.matches("dt") {
                    isPl011 = value.matches("pl011")
                }
            }
            start = end + 1
        }
        if !hasAddress || (isPorts && address > 0xfff8) { return nil }
    }

    /// The registers, or nil when they do not fit in the address space.
    var range: RegisterRange? {
        if isPorts { return .ports(UInt16(truncatingIfNeeded: address), count: 8) }
        let size: UInt64 = isPl011 ? 0x1000 : 8 * UInt64(stride)
        if address.addingReportingOverflow(size).overflow { return nil }
        return .memory(PhysicalRange(base: Address(address), size: size))
    }
}

// MARK: Reading bytes

extension RawSpan {
    /// Whether `count` bytes are at `offset`.
    func has(_ offset: Int, _ count: Int) -> Bool { offset >= 0 && count >= 0 && offset <= byteCount - count }

    func byte(_ offset: Int) -> UInt8? { has(offset, 1) ? load(fromByteOffset: offset, as: UInt8.self) : nil }
    func big32(_ offset: Int) -> UInt32? {
        has(offset, 4) ? load(fromByteOffset: offset, as: UInt32.self, .bigEndian) : nil
    }
    func big64(_ offset: Int) -> UInt64? {
        has(offset, 8) ? load(fromByteOffset: offset, as: UInt64.self, .bigEndian) : nil
    }
    func little16(_ offset: Int) -> UInt16? {
        has(offset, 2) ? load(fromByteOffset: offset, as: UInt16.self, .littleEndian) : nil
    }
    func little32(_ offset: Int) -> UInt32? {
        has(offset, 4) ? load(fromByteOffset: offset, as: UInt32.self, .littleEndian) : nil
    }
    func little64(_ offset: Int) -> UInt64? {
        has(offset, 8) ? load(fromByteOffset: offset, as: UInt64.self, .littleEndian) : nil
    }

    @_lifetime(copy self)
    func part(_ offset: Int, _ count: Int) -> RawSpan? {
        has(offset, count) ? extracting(offset..<offset + count) : nil
    }

    /// Up to the first zero byte, or all of it.
    @_lifetime(copy self)
    func text() -> RawSpan {
        var end = 0
        while end < byteCount, load(fromByteOffset: end, as: UInt8.self) != 0 { end += 1 }
        return extracting(0..<end)
    }

    func matches(_ text: StaticString) -> Bool { equals(text.bytes) }

    func equals(_ other: RawSpan) -> Bool {
        guard byteCount == other.byteCount else { return false }
        for index in 0..<byteCount where load(fromByteOffset: index, as: UInt8.self)
            != other.load(fromByteOffset: index, as: UInt8.self) { return false }
        return true
    }

    /// Whether the text begins with `prefix`.
    func starts(with prefix: StaticString) -> Bool {
        let other = prefix.bytes
        return part(0, other.byteCount)?.equals(other) ?? false
    }

    /// A number as C writes it: "0x1f", "017", "31". All of the text.
    func number() -> UInt64? {
        var index = 0
        var base: UInt64 = 10
        if byte(0) == 0x30, let next = byte(1), next == 0x78 || next == 0x58 {
            base = 16
            index = 2
        } else if byte(0) == 0x30, byteCount > 1 {
            base = 8
            index = 1
        }
        guard index < byteCount else { return nil }
        var value: UInt64 = 0
        while index < byteCount {
            let character = load(fromByteOffset: index, as: UInt8.self)
            let digit: UInt64
            switch character {
            case 0x30...0x39: digit = UInt64(character - 0x30)
            case 0x41...0x46: digit = UInt64(character - 0x41 + 10)
            case 0x61...0x66: digit = UInt64(character - 0x61 + 10)
            default: return nil
            }
            let (product, first) = value.multipliedReportingOverflow(by: base)
            let (sum, second) = product.addingReportingOverflow(digit)
            if digit >= base || first || second { return nil }
            value = sum
            index += 1
        }
        return value
    }
}

// MARK: Sorting

extension Table where Element: BitwiseCopyable {
    /// Heapsort: no memory, and never slower than n log n, whatever firmware wrote.
    mutating func sort(by isBefore: (Element, Element) -> Bool) {
        var start = count / 2
        while start > 0 {
            start -= 1
            sink(start, count, isBefore)
        }
        var end = count
        while end > 1 {
            end -= 1
            swap(0, end)
            sink(0, end, isBefore)
        }
    }

    private mutating func sink(_ start: Int, _ end: Int, _ isBefore: (Element, Element) -> Bool) {
        var parent = start
        while true {
            var child = 2 * parent + 1
            if child >= end { return }
            if child + 1 < end, isBefore(self[child], self[child + 1]) { child += 1 }
            if !isBefore(self[parent], self[child]) { return }
            swap(parent, child)
            parent = child
        }
    }

    private mutating func swap(_ one: Int, _ other: Int) {
        let kept = self[one]
        self[one] = self[other]
        self[other] = kept
    }
}
