// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// The ISA that a description is for.
public enum Isa: Equatable, Sendable { case amd64, arm64, riscv64 }

public struct BlockId: Equatable, BitwiseCopyable, Sendable {
    public let index: UInt16
    public init(_ index: UInt16) { self.index = index }
    var place: Int { Int(index) }
}

/// Into the graph's table of text. 0: none.
public struct NameId: Equatable, BitwiseCopyable, Sendable {
    public let index: UInt16
    public init(_ index: UInt16) { self.index = index }
    public static var none: NameId { NameId(0) }
}

/// A short piece of text from a description. A longer one is cut.
public struct Name: BitwiseCopyable {
    public static var limit: Int { 47 }
    var bytes = InlineArray<47, UInt8>(repeating: 0)
    public private(set) var count: UInt8 = 0

    init() {}
    init(_ text: RawSpan) {
        for index in 0..<min(text.byteCount, Self.limit) { append(text.load(fromByteOffset: index, as: UInt8.self)) }
    }
    init(_ text: StaticString) { self.init(text.bytes) }

    mutating func append(_ byte: UInt8) {
        guard Int(count) < Self.limit else { return }
        bytes[Int(count)] = byte
        count += 1
    }

    /// Lower-case hexadecimal, with no leading zeros.
    mutating func append(hex value: UInt64) {
        var shift = 60
        while shift > 0, value >> shift == 0 { shift -= 4 }
        while shift >= 0 {
            let digit = UInt8(truncatingIfNeeded: value >> shift & 15)
            append(digit < 10 ? 0x30 + digit : 0x57 + digit)
            shift -= 4
        }
    }

    public func matches(_ text: StaticString) -> Bool {
        let other = text.bytes
        guard other.byteCount == Int(count) else { return false }
        for index in 0..<Int(count) where bytes[index] != other.load(fromByteOffset: index, as: UInt8.self) { return false }
        return true
    }

    func matches(_ other: borrowing Name) -> Bool {
        guard count == other.count else { return false }
        for index in 0..<Int(count) where bytes[index] != other.bytes[index] { return false }
        return true
    }
}

extension Message.Line {
    public mutating func appendInterpolation(_ name: Name) {
        for index in 0..<Int(name.count) {
            let byte = name.bytes[index]
            append(byte < 0x20 || byte >= 0x7f ? 0x3f : byte)
        }
    }
}

/// Physical memory from `base`. `base + size` fits in 64 bits.
public struct PhysicalRange: Equatable, BitwiseCopyable, Sendable {
    public let base: Address<Physical>
    public let size: UInt64
}

public enum RegisterRange: Equatable, BitwiseCopyable {
    case memory(PhysicalRange)
    case ports(UInt16, count: UInt16)
}

public struct NamedRange: BitwiseCopyable {
    public let range: RegisterRange
    public let name: NameId
}

public enum InterruptControllerKind: Equatable, BitwiseCopyable {
    case localApic
    /// `base` is the first global line that it has.
    case ioApic(base: UInt32)
    case gicV3, gicIts, riscvCpu, plic, aplic, imsic
}

public enum TimerKind: Equatable, BitwiseCopyable {
    case localApic, hpet, armGeneric, riscvSbi
    /// ACPI's power-management timer, only to measure other clocks with. `isWide`: 32 bits, not 24.
    case acpiPowerManagement(isWide: Bool)
}

public enum UartKind: Equatable, BitwiseCopyable {
    /// `stride` bytes from a register to the next, each read and written `width` bytes wide.
    case ns16550(stride: UInt8, width: UInt8)
    case pl011
}

public enum PsciCall: Equatable, BitwiseCopyable { case smc, hvc }

public enum PeerKind: Equatable, BitwiseCopyable {
    case psci(PsciCall)
    case sbi
}

/// riscv64: what a hart says it has.
public struct RiscvFeatures: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var i: Self { Self(rawValue: 1 << 0) }
    public static var m: Self { Self(rawValue: 1 << 1) }
    public static var a: Self { Self(rawValue: 1 << 2) }
    public static var f: Self { Self(rawValue: 1 << 3) }
    public static var d: Self { Self(rawValue: 1 << 4) }
    public static var c: Self { Self(rawValue: 1 << 5) }
    public static var v: Self { Self(rawValue: 1 << 6) }
    public static var h: Self { Self(rawValue: 1 << 7) }
    public static var zicbom: Self { Self(rawValue: 1 << 8) }
    public static var zicboz: Self { Self(rawValue: 1 << 9) }
    public static var zicsr: Self { Self(rawValue: 1 << 10) }
    public static var zifencei: Self { Self(rawValue: 1 << 11) }
    public static var zba: Self { Self(rawValue: 1 << 12) }
    public static var zbb: Self { Self(rawValue: 1 << 13) }
    public static var zbs: Self { Self(rawValue: 1 << 14) }
    public static var sstc: Self { Self(rawValue: 1 << 15) }
    public static var ssaia: Self { Self(rawValue: 1 << 16) }
    public static var svpbmt: Self { Self(rawValue: 1 << 17) }
    public static var svnapot: Self { Self(rawValue: 1 << 18) }
    public static var svinval: Self { Self(rawValue: 1 << 19) }
    public static var sscofpmf: Self { Self(rawValue: 1 << 20) }
}

public struct CpuDescription: Equatable, BitwiseCopyable {
    /// APIC id, MPIDR, hart id.
    public let hardwareId: UInt64
    public let canStart: Bool
    /// ACPI's processor UID.
    public let firmwareId: UInt32
    public let features: RiscvFeatures
}

public enum BlockKind: Equatable, BitwiseCopyable {
    case cpu(CpuDescription)
    case interruptController(InterruptControllerKind)
    case timer(TimerKind)
    case uart(UartKind)
    case pciHost
    case peer(PeerKind)
    /// A simple bus: nothing has to be started to reach what is on it.
    case bus
    /// Kept, so that an edge to it exists.
    case unknown

    var isController: Bool { if case .interruptController = self { true } else { false } }
}

public enum Trigger: Equatable, BitwiseCopyable { case edgeRising, edgeFalling, edgeBoth, levelHigh, levelLow, asIs }

public struct InterruptSpec: BitwiseCopyable {
    /// The number for an entry that names no line, and for one of a controller we do not know.
    public static var noNumber: UInt32 { .max }
    /// In the controller's own numbering.
    public var number: UInt32
    public var trigger: Trigger
    /// As firmware wrote them, `cellCount` of them. ACPI has none.
    public var cells: InlineArray<4, UInt32>
    public var cellCount: UInt8

    init(number: UInt32, trigger: Trigger) {
        self.number = number
        self.trigger = trigger
        cells = InlineArray(repeating: 0)
        cellCount = 0
    }
}

public enum EdgeKind: BitwiseCopyable {
    /// The parent.
    case bus
    case interrupt(InterruptSpec)
    case messageInterrupts
    /// A CPU, by a peer.
    case startedBy
}

public struct Edge: BitwiseCopyable {
    public let kind: EdgeKind
    public let to: BlockId
    /// The entry's position in the property or table it is from.
    public let index: UInt16
    public let name: NameId
}

/// Where a block was described.
public enum SourceReference: Equatable, BitwiseCopyable {
    /// The offset of a devicetree node in the blob.
    case node(UInt32)
    /// An ACPI table, and the offset of the entry in it.
    case table(signature: UInt32, offset: UInt32)
    /// The loader's settings, or what every PC has.
    case loader
}

public struct Block: BitwiseCopyable {
    public let kind: BlockKind
    let firstRange: UInt16, rangeCount: UInt8
    let firstEdge: UInt16, edgeCount: UInt16
    /// Firmware says so. It never starts.
    public let isDisabled: Bool
    /// The description of it is faulty. It never starts.
    public internal(set) var isWrong: Bool
    public let source: SourceReference
    public let name: NameId
}

/// M1's few clocks.
public struct Clocks: BitwiseCopyable {
    /// riscv64's counter.
    public internal(set) var timebase: UInt64?
    /// The ARM timer's, when the devicetree corrects what the CPU says.
    public internal(set) var armTimer: UInt64?
}

/// Where one of the PC's 16 old interrupt lines went.
public struct LegacyLine: BitwiseCopyable {
    public let number: UInt32
    public let trigger: Trigger
}

/// An interrupt that cannot be masked.
public enum NonMaskable: BitwiseCopyable {
    /// A local APIC's LINT pin, on the CPU with that firmware id, or on every CPU.
    case pin(cpu: UInt32?, pin: UInt8, trigger: Trigger)
    case line(UInt32, trigger: Trigger)
}

/// What a devicetree says of clocks, power and the rest, which nothing reads yet.
public struct UnreadProperties: BitwiseCopyable {
    public static var kinds: Int { 18 }
    public internal(set) var counts = InlineArray<18, UInt32>(repeating: 0)

    public static func name(_ kind: Int) -> StaticString {
        switch kind {
        case 0: "clocks"
        case 1: "clock-names"
        case 2: "assigned-clocks"
        case 3: "power-domains"
        case 4: "resets"
        case 5: "reset-names"
        case 6: "pinctrl-*"
        case 7: "*-supply"
        case 8: "*-gpios"
        case 9: "dmas"
        case 10: "iommus"
        case 11: "phys"
        case 12: "interrupt-map"
        case 13: "msi-map"
        case 14: "operating-points"
        case 15: "memory-region"
        case 16: "thermal-sensors"
        default: "interconnects"
        }
    }
}

/// The machine as firmware describes it: blocks, and the edges between them. It does not
/// change after `resolve`.
public struct Graph: ~Copyable {
    var blocks: Table<Block>
    let edges: Table<Edge>
    let ranges: Table<NamedRange>
    let names: Table<Name>
    /// For each block, where its dependents begin in `dependentTable`, and one more.
    let dependentStarts: Table<UInt32>
    let dependentTable: Table<BlockId>
    let cpuTable: Table<BlockId>
    let nonMaskableTable: Table<NonMaskable>
    public let console: BlockId?
    public let clocks: Clocks
    public let legacyLines: InlineArray<16, LegacyLine>
    /// Old 8259 controllers are there, and must be masked.
    public let hasLegacyControllers: Bool
    public let unread: UnreadProperties

    public var count: Int { blocks.count }

    public borrowing func block(_ id: BlockId) -> Block { blocks[id.place] }

    /// In the order of the source.
    @_lifetime(borrow self)
    public borrowing func edges(of id: BlockId) -> TableSlice<Edge> {
        let block = blocks[id.place]
        return edges.slice(first: Int(block.firstEdge), count: Int(block.edgeCount))
    }

    @_lifetime(borrow self)
    public borrowing func ranges(of id: BlockId) -> TableSlice<NamedRange> {
        let block = blocks[id.place]
        return ranges.slice(first: Int(block.firstRange), count: Int(block.rangeCount))
    }

    /// The blocks with an edge to this one: one for each edge.
    @_lifetime(borrow self)
    public borrowing func dependents(of id: BlockId) -> TableSlice<BlockId> {
        let first = Int(dependentStarts[id.place])
        return dependentTable.slice(first: first, count: Int(dependentStarts[id.place + 1]) - first)
    }

    /// The CPUs, the one that booted first.
    @_lifetime(borrow self)
    public borrowing func cpus() -> TableSlice<BlockId> { cpuTable.slice(first: 0, count: cpuTable.count) }

    @_lifetime(borrow self)
    public borrowing func nonMaskable() -> TableSlice<NonMaskable> {
        nonMaskableTable.slice(first: 0, count: nonMaskableTable.count)
    }

    public borrowing func name(_ id: NameId) -> Name {
        id.index == 0 || Int(id.index) > names.count ? Name() : names[Int(id.index) - 1]
    }

    /// The first block of this name.
    public borrowing func block(named text: StaticString) -> BlockId? {
        for place in 0..<count where name(blocks[place].name).matches(text) { return BlockId(UInt16(place)) }
        return nil
    }

    public borrowing func parent(of id: BlockId) -> BlockId? {
        // The bus edge, when there is one, is the first.
        let all = edges(of: id)
        if all.count > 0, case .bus = all[0].kind { return all[0].to }
        return nil
    }

    /// Whether `edge` of `source` must have its target started first.
    borrowing func mustStartFirst(_ edge: Edge, from source: BlockId) -> Bool {
        if edge.to == source || blocks[source.place].isDisabled { return false }
        let target = blocks[edge.to.place]
        if target.isDisabled { return false }
        switch target.kind {
        case .bus, .cpu: return false
        case .unknown: if case .interrupt = edge.kind { return false } else { return true }
        default: return true
        }
    }
}

// MARK: The graph as text

extension Resolved {
    /// The whole graph, a line at a time, in a form that tests compare.
    public borrowing func report(_ line: (borrowing Message) -> Void) {
        line(isAcpi ? "source: acpi" : "source: devicetree")
        if let console = graph.console { line("console: #\(console.index) \(graph.name(graph.block(console).name))") }
        let cpus = graph.cpus()
        for index in 0..<cpus.count { line("cpu \(index): #\(cpus[index].index)") }
        if let timebase = graph.clocks.timebase { line("clock timebase: \(timebase)") }
        if let clock = graph.clocks.armTimer { line("clock arm-timer: \(clock)") }
        if graph.hasLegacyControllers { line("8259 controllers") }
        for index in 0..<16 {
            let old = graph.legacyLines[index]
            if old.number != UInt32(index) || old.trigger != .edgeRising {
                line("old line \(index): line \(old.number) \(Self.text(old.trigger))")
            }
        }
        let nonMaskable = graph.nonMaskable()
        for index in 0..<nonMaskable.count {
            switch nonMaskable[index] {
            case .pin(let cpu?, let pin, let trigger): line("nmi: cpu \(cpu) pin \(pin) \(Self.text(trigger))")
            case .pin(nil, let pin, let trigger): line("nmi: every cpu pin \(pin) \(Self.text(trigger))")
            case .line(let number, let trigger): line("nmi: line \(number) \(Self.text(trigger))")
            }
        }
        for place in 0..<graph.count { report(BlockId(UInt16(place)), line) }
        var next = 0
        while next < order.count {
            var message = Message.Line(literalCapacity: 0, interpolationCount: 0)
            message.appendLiteral("order:")
            for index in next..<min(next + 16, order.count) {
                message.appendLiteral(" ")
                message.appendInterpolation(order.block(index).index)
            }
            next += 16
            line(Message(stringInterpolation: message))
        }
        for index in 0..<faults.count { report(faults[index], line) }
        if faults.dropped > 0 { line("and \(faults.dropped) more faults") }
        for kind in 0..<UnreadProperties.kinds where graph.unread.counts[kind] > 0 {
            line("unread \(UnreadProperties.name(kind)): \(graph.unread.counts[kind])")
        }
    }

    private borrowing func report(_ id: BlockId, _ line: (borrowing Message) -> Void) {
        let block = graph.block(id)
        var head = Message.Line(literalCapacity: 0, interpolationCount: 0)
        head.appendInterpolation("#")
        head.appendInterpolation(id.index)
        head.appendLiteral(" ")
        switch block.kind {
        case .cpu: head.appendLiteral("cpu")
        case .interruptController(let kind):
            switch kind {
            case .localApic: head.appendLiteral("local-apic")
            case .ioApic(let base):
                head.appendLiteral("io-apic base ")
                head.appendInterpolation(base)
            case .gicV3: head.appendLiteral("gic-v3")
            case .gicIts: head.appendLiteral("gic-its")
            case .riscvCpu: head.appendLiteral("riscv-intc")
            case .plic: head.appendLiteral("plic")
            case .aplic: head.appendLiteral("aplic")
            case .imsic: head.appendLiteral("imsic")
            }
        case .timer(let kind):
            switch kind {
            case .localApic: head.appendLiteral("local-apic-timer")
            case .hpet: head.appendLiteral("hpet")
            case .armGeneric: head.appendLiteral("arm-timer")
            case .riscvSbi: head.appendLiteral("sbi-timer")
            case .acpiPowerManagement(let isWide): head.appendLiteral(isWide ? "pm-timer 32-bit" : "pm-timer 24-bit")
            }
        case .uart(.pl011): head.appendLiteral("pl011")
        case .uart(.ns16550(let stride, let width)):
            head.appendLiteral("ns16550 stride ")
            head.appendInterpolation(stride)
            head.appendLiteral(" width ")
            head.appendInterpolation(width)
        case .pciHost: head.appendLiteral("pci-host")
        case .peer(.sbi): head.appendLiteral("sbi")
        case .peer(.psci(.smc))  : head.appendLiteral("psci smc")
        case .peer(.psci(.hvc)): head.appendLiteral("psci hvc")
        case .bus: head.appendLiteral("bus")
        case .unknown: head.appendLiteral("unknown")
        }
        head.appendLiteral(" ")
        head.appendInterpolation(graph.name(block.name))
        switch states.state(of: id) {
        case .described: break
        case .disabled: head.appendLiteral(" [disabled]")
        case .wrong: head.appendLiteral(" [wrong]")
        case .waiting(let provider):
            head.appendLiteral(" [waiting on #")
            head.appendInterpolation(provider.index)
            head.appendLiteral("]")
        case .starting: head.appendLiteral(" [starting]")
        case .started: head.appendLiteral(" [started]")
        case .failed(let error):
            head.appendLiteral(" [failed ")
            head.appendInterpolation(error)
            head.appendLiteral("]")
        case .noDriver: head.appendLiteral(" [no driver]")
        }
        line(Message(stringInterpolation: head))
        if case .cpu(let cpu) = block.kind {
            let startable: StaticString = cpu.canStart ? "startable" : "not-startable"
            line("  id \(hex: cpu.hardwareId) uid \(cpu.firmwareId) \(startable) features \(hex: cpu.features.rawValue)")
        }
        let ranges = graph.ranges(of: id)
        for index in 0..<ranges.count {
            let range = ranges[index]
            var text = Message.Line(literalCapacity: 0, interpolationCount: 0)
            switch range.range {
            case .memory(let memory):
                text.appendLiteral("  memory ")
                text.appendInterpolation(memory.base)
                text.appendLiteral("+")
                text.appendInterpolation(hex: memory.size)
            case .ports(let port, let count):
                text.appendLiteral("  ports ")
                text.appendInterpolation(hex: port)
                text.appendLiteral("+")
                text.appendInterpolation(count)
            }
            if range.name != .none {
                text.appendLiteral(" ")
                text.appendInterpolation(graph.name(range.name))
            }
            line(Message(stringInterpolation: text))
        }
        let edges = graph.edges(of: id)
        for index in 0..<edges.count {
            let edge = edges[index]
            switch edge.kind {
            case .bus: line("  bus -> #\(edge.to.index)")
            case .startedBy: line("  started-by -> #\(edge.to.index)")
            case .messageInterrupts: line("  msi \(edge.index) -> #\(edge.to.index)")
            case .interrupt(let spec):
                var text = Message.Line(literalCapacity: 0, interpolationCount: 0)
                text.appendLiteral("  irq ")
                text.appendInterpolation(edge.index)
                text.appendLiteral(" -> #")
                text.appendInterpolation(edge.to.index)
                if spec.number == InterruptSpec.noNumber {
                    text.appendLiteral(" no line")
                } else {
                    text.appendLiteral(" line ")
                    text.appendInterpolation(spec.number)
                }
                text.appendLiteral(" ")
                text.appendLiteral(Self.text(spec.trigger))
                if edge.name != .none {
                    text.appendLiteral(" ")
                    text.appendInterpolation(graph.name(edge.name))
                }
                if spec.cellCount > 0 {
                    text.appendLiteral(" <")
                    for cell in 0..<Int(spec.cellCount) {
                        if cell > 0 { text.appendLiteral(" ") }
                        text.appendInterpolation(hex: spec.cells[cell])
                    }
                    text.appendLiteral(">")
                }
                line(Message(stringInterpolation: text))
            }
        }
    }

    private borrowing func report(_ fault: Fault, _ line: (borrowing Message) -> Void) {
        var text = Message.Line(literalCapacity: 0, interpolationCount: 0)
        text.appendLiteral("fault: ")
        text.appendLiteral(fault.kind.text)
        if let block = fault.block {
            text.appendLiteral(" #")
            text.appendInterpolation(block.index)
        }
        if let other = fault.other {
            text.appendLiteral(" #")
            text.appendInterpolation(other.index)
        }
        switch fault.source {
        case .node(let offset):
            text.appendLiteral(" node ")
            text.appendInterpolation(hex: offset)
        case .table(let signature, let offset):
            text.appendLiteral(" table ")
            for shift in [0, 8, 16, 24] as InlineArray<4, Int> where signature >> shift & 0xff != 0 {
                let byte = UInt8(truncatingIfNeeded: signature >> shift)
                text.append(byte < 0x20 || byte >= 0x7f ? 0x3f : byte)
            }
            text.appendLiteral(" at ")
            text.appendInterpolation(hex: offset)
        case .loader: break
        }
        if fault.detail != 0 {
            text.appendLiteral(" ")
            text.appendInterpolation(hex: fault.detail)
        }
        line(Message(stringInterpolation: text))
    }

    private static func text(_ trigger: Trigger) -> StaticString {
        switch trigger {
        case .edgeRising: "edge-rising"
        case .edgeFalling: "edge-falling"
        case .edgeBoth: "edge-both"
        case .levelHigh: "level-high"
        case .levelLow: "level-low"
        case .asIs: "as-is"
        }
    }
}
