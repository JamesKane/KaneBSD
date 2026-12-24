// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The flattened devicetree. Every offset, length and count is the firmware's, and is
// checked before it is used.

public enum DeviceTree {
    /// The largest blob that is accepted.
    public static var sizeLimit: Int { 2 << 20 }
    static var depthLimit: Int { 32 }
    static var nodeLimit: Int { 16384 }
    /// The most entries of one `ranges` that are looked at.
    static var rangesLimit: Int { 1024 }

    /// The size that the header gives, so that the whole blob can be mapped. Nil when the
    /// bytes, 8 or more, are not the start of a blob that would be accepted.
    public static func size(ofHeader header: RawSpan) -> Int? {
        guard header.big32(0) == 0xd00d_feed, let size = header.big32(4), size >= 40, size <= sizeLimit else { return nil }
        return Int(size)
    }

    /// Calls `body` with each region that no one else may use: the header's reservation
    /// block, the root's `memreserve`, and what is under `/reserved-memory` with a `reg`.
    /// `isUnmapped`: it must not be mapped either (`no-map`). Needs no allocation.
    public static func reservedMemory(in blob: RawSpan, _ body: (PhysicalRange, _ isUnmapped: Bool) -> Void)
        throws(Errno) {
        let tree = try Tree(blob)
        _ = try tree.countNodes()

        func give(_ base: UInt64, _ size: UInt64, _ isUnmapped: Bool) {
            // One that ends past the last address, or at it, has no end to count to.
            guard size > 0, !base.addingReportingOverflow(size).overflow else { return }
            body(PhysicalRange(base: Address(base), size: size), isUnmapped)
        }
        var at = tree.reservations
        while let base = tree.blob.big64(at), let size = tree.blob.big64(at + 8), base != 0 || size != 0 {
            give(base, size, false)
            at += 16
        }

        /// Each `reg` entry, in cells of the widths given.
        func each(_ tree: borrowing Tree, _ reg: Extent, _ addressCells: UInt32, _ sizeCells: UInt32, _ isUnmapped: Bool) {
            guard addressCells >= 1, addressCells <= 2, sizeCells >= 1, sizeCells <= 2 else { return }
            let entry = Int(addressCells + sizeCells) * 4
            var at = reg.offset
            while at + entry <= reg.offset + reg.length {
                if let base = tree.number(at, cells: Int(addressCells)),
                   let size = tree.number(at + Int(addressCells) * 4, cells: Int(sizeCells)) {
                    give(base, size, isUnmapped)
                }
                at += entry
            }
        }

        var depth = 0
        var offset = tree.structureStart
        var rootAddress: UInt32 = 2, rootSize: UInt32 = 1
        var memreserve = Extent()
        var isReserved = false
        var address: UInt32 = 2, size: UInt32 = 1
        var reg = Extent(), isDisabled = false, isUnmapped = false
        while true {
            let (token, next) = try tree.token(at: offset)
            offset = next
            switch token {
            case .begin(let name, let length):
                depth += 1
                if depth == 2 { isReserved = tree.blob.part(name, length)?.matches("reserved-memory") ?? false }
                if depth == 3 { (reg, isDisabled, isUnmapped) = (Extent(), false, false) }
            case .end:
                if depth == 3, isReserved, !isDisabled { each(tree, reg, address, size, isUnmapped) }
                depth -= 1
            case .property(let name, let value):
                if depth == 1 {
                    if tree.isProperty(name, "#address-cells") { rootAddress = tree.blob.big32(value.offset) ?? 0 }
                    if tree.isProperty(name, "#size-cells") { rootSize = tree.blob.big32(value.offset) ?? 0 }
                    if tree.isProperty(name, "memreserve") { memreserve = value }
                } else if depth == 2, isReserved {
                    if tree.isProperty(name, "#address-cells") { address = tree.blob.big32(value.offset) ?? 0 }
                    if tree.isProperty(name, "#size-cells") { size = tree.blob.big32(value.offset) ?? 0 }
                } else if depth == 3, isReserved {
                    if tree.isProperty(name, "reg") { reg = value }
                    if tree.isProperty(name, "no-map") { isUnmapped = true }
                    if tree.isProperty(name, "status") { isDisabled = !tree.isOkay(value) }
                }
            case .nothing: break
            case .finish:
                each(tree, memreserve, rootAddress, rootSize, false)
                return
            }
        }
    }
}

/// Bytes of the blob. An offset of 0, which holds the header, means that there are none.
struct Extent: BitwiseCopyable {
    var offset = 0
    var length = 0
    var isPresent: Bool { offset != 0 }
}

enum Token: BitwiseCopyable {
    case begin(name: Int, length: Int)
    case end
    case property(name: Int, value: Extent)
    case nothing
    case finish
}

/// A blob whose header has been checked.
/// It holds only the blob, and reads where things are from the header each time: a
/// `~Escapable` struct of more than a few words makes the optimiser count "references" to
/// it, which are none, and the build's check does not know that.
struct Tree: ~Escapable {
    let blob: RawSpan

    var structureStart: Int { header(8) }
    var structureEnd: Int {
        // Version 16 does not say how large the structure is: it has an end of its own.
        header(20) >= 17 ? header(8) + header(36) : blob.byteCount
    }
    var stringsStart: Int { header(12) }
    var stringsLength: Int { header(32) }
    var reservations: Int { header(16) }

    private func header(_ offset: Int) -> Int { Int(blob.big32(offset) ?? 0) }

    @_lifetime(copy blob)
    init(_ blob: RawSpan) throws(Errno) {
        guard let size = blob.has(0, 40) ? DeviceTree.size(ofHeader: blob) : nil, size <= blob.byteCount,
              let structOffset = blob.big32(8), let stringsOffset = blob.big32(12), let reservations = blob.big32(16),
              let version = blob.big32(20), let compatible = blob.big32(24), let stringsSize = blob.big32(32),
              let structSize = blob.big32(36), version >= 16, compatible <= 17 else { throw .EINVAL }
        guard structOffset >= 40, structOffset & 3 == 0, structOffset <= size,
              version < 17 || structSize <= size - Int(structOffset),
              stringsOffset >= 40, stringsSize <= size, stringsOffset <= size - Int(stringsSize),
              reservations >= 40, reservations <= size - 16 else { throw .EINVAL }
        self.blob = blob.extracting(first: size)
    }

    /// The token at `offset`, and the offset of the next, which is always further.
    func token(at offset: Int) throws(Errno) -> (Token, Int) {
        let limit = structureEnd
        guard offset + 4 <= limit, let kind = blob.big32(offset) else { throw .EINVAL }
        var next = offset + 4
        switch kind {
        case 1:
            var end = next
            while end < limit, blob.byte(end) != 0 { end += 1 }
            guard end < limit else { throw .EINVAL }
            return (.begin(name: next, length: end - next), (end + 4) & ~3)
        case 2: return (.end, next)
        case 3:
            guard next + 8 <= limit, let length = blob.big32(next), let name = blob.big32(next + 4) else { throw .EINVAL }
            next += 8
            guard Int(length) <= limit - next else { throw .EINVAL }
            return (.property(name: Int(name), value: Extent(offset: next, length: Int(length))),
                    (next + Int(length) + 3) & ~3)
        case 4: return (.nothing, next)
        case 9: return (.finish, next)
        default: throw .EINVAL
        }
    }

    /// Checks the whole structure: one root, ends that match, no more than 32 deep.
    func countNodes() throws(Errno) -> Int {
        var offset = structureStart
        var depth = 0
        var nodes = 0
        while true {
            let (token, next) = try token(at: offset)
            offset = next
            switch token {
            case .begin:
                guard depth < DeviceTree.depthLimit, depth > 0 || nodes == 0 else { throw .EINVAL }
                depth += 1
                nodes += 1
            case .end:
                guard depth > 0 else { throw .EINVAL }
                depth -= 1
            case .property: guard depth > 0 else { throw .EINVAL }
            case .nothing: break
            case .finish:
                guard depth == 0, nodes > 0 else { throw .EINVAL }
                return nodes
            }
        }
    }

    /// Whether the name at `name` in the strings block is `text`.
    func isProperty(_ name: Int, _ text: StaticString) -> Bool {
        let wanted = text.bytes
        guard name >= 0, name < stringsLength - wanted.byteCount else { return false }
        let at = stringsStart + name
        return blob.part(at, wanted.byteCount)?.equals(wanted) == true && blob.byte(at + wanted.byteCount) == 0
    }

    /// One or two cells as a number.
    func number(_ offset: Int, cells: Int) -> UInt64? {
        cells == 1 ? blob.big32(offset).map { UInt64($0) } : blob.big64(offset)
    }

    func isOkay(_ status: Extent) -> Bool {
        guard let value = blob.part(status.offset, status.length)?.text() else { return false }
        return value.matches("okay") || value.matches("ok")
    }
}

// MARK: The nodes

private enum Key {
    static var compatible: Int { 0 }
    static var status: Int { 1 }
    static var reg: Int { 2 }
    static var ranges: Int { 3 }
    static var interrupts: Int { 4 }
    static var interruptsExtended: Int { 5 }
    static var interruptParent: Int { 6 }
    static var interruptNames: Int { 7 }
    static var regNames: Int { 8 }
    static var addressCells: Int { 9 }
    static var sizeCells: Int { 10 }
    static var interruptCells: Int { 11 }
    static var phandle: Int { 12 }
    static var msiParent: Int { 13 }
    static var msiCells: Int { 14 }
    static var deviceType: Int { 15 }
    static var isaExtensions: Int { 16 }
    static var isa: Int { 17 }
    static var regIoWidth: Int { 18 }
    static var regShift: Int { 19 }
    static var method: Int { 20 }
    static var enableMethod: Int { 21 }
    static var clockFrequency: Int { 22 }
    static var timebaseFrequency: Int { 23 }
    static var interruptController: Int { 24 }
    static var interruptMap: Int { 25 }
    static var mmuType: Int { 26 }
    static var stdoutPath: Int { 27 }
    static var count: Int { 28 }

    static func name(_ key: Int) -> StaticString {
        switch key {
        case compatible: "compatible"
        case status: "status"
        case reg: "reg"
        case ranges: "ranges"
        case interrupts: "interrupts"
        case interruptsExtended: "interrupts-extended"
        case interruptParent: "interrupt-parent"
        case interruptNames: "interrupt-names"
        case regNames: "reg-names"
        case addressCells: "#address-cells"
        case sizeCells: "#size-cells"
        case interruptCells: "#interrupt-cells"
        case phandle: "phandle"
        case msiParent: "msi-parent"
        case msiCells: "#msi-cells"
        case deviceType: "device_type"
        case isaExtensions: "riscv,isa-extensions"
        case isa: "riscv,isa"
        case regIoWidth: "reg-io-width"
        case regShift: "reg-shift"
        case method: "method"
        case enableMethod: "enable-method"
        case clockFrequency: "clock-frequency"
        case timebaseFrequency: "timebase-frequency"
        case interruptController: "interrupt-controller"
        case interruptMap: "interrupt-map"
        case mmuType: "mmu-type"
        default: "stdout-path"
        }
    }
}

/// What the first `compatible` string that we know says a node is.
private enum Match: BitwiseCopyable {
    case unknown, bus, gicV3, gicIts, riscvCpu, plic, aplic, imsic, armTimer, ns16550, pl011, pciHost, psci

    static func of(_ text: RawSpan) -> Match {
        if text.matches("simple-bus") || text.matches("simple-mfd") { return .bus }
        if text.matches("arm,gic-v3") { return .gicV3 }
        if text.matches("arm,gic-v3-its") { return .gicIts }
        if text.matches("riscv,cpu-intc") { return .riscvCpu }
        if text.matches("riscv,plic0") || text.matches("sifive,plic-1.0.0") { return .plic }
        if text.matches("riscv,aplic") { return .aplic }
        if text.matches("riscv,imsics") { return .imsic }
        if text.matches("arm,armv8-timer") || text.matches("arm,armv7-timer") { return .armTimer }
        if text.matches("ns16550a") || text.matches("ns16550") || text.matches("snps,dw-apb-uart") { return .ns16550 }
        if text.matches("arm,pl011") { return .pl011 }
        if text.matches("pci-host-ecam-generic") || text.matches("pci-host-cam-generic") { return .pciHost }
        if text.matches("arm,psci") || text.matches("arm,psci-0.2") || text.matches("arm,psci-1.0") { return .psci }
        return .unknown
    }
}

private struct Node: BitwiseCopyable {
    static var none: UInt16 { .max }
    var parent: UInt16
    var block = Node.none
    var offset: Int
    var name: Extent
    var match = Match.unknown
    var isDisabled = false
    var properties = InlineArray<28, Extent>(repeating: Extent())
}

private struct NodePhandle: BitwiseCopyable {
    var value: UInt32
    var node: UInt16
}

private struct Nodes: ~Copyable, ~Escapable {
    let tree: Tree
    var table: Table<Node>
    /// Sorted by value, the first node of each value only.
    var phandles: Table<NodePhandle>
    var unread = UnreadProperties()
    var duplicates = 0
    var isCut = false

    @_lifetime(copy tree)
    init(_ tree: Tree) throws(Errno) {
        let count = min(try tree.countNodes(), DeviceTree.nodeLimit)
        var table = try Table<Node>(capacity: count)
        var stack = InlineArray<32, UInt16>(repeating: Node.none)
        var depth = 0
        var offset = tree.structureStart
        var isCut = false
        var unread = UnreadProperties()
        walk: while true {
            let (token, next) = try tree.token(at: offset)
            switch token {
            case .begin(let name, let length):
                var index = Node.none
                if table.count < table.capacity {
                    index = UInt16(table.count)
                    let parent = depth == 0 ? Node.none : stack[depth - 1]
                    try table.append(Node(parent: parent, offset: offset, name: Extent(offset: name, length: length)))
                } else {
                    isCut = true
                }
                stack[depth] = index
                depth += 1
            case .end: depth -= 1
            case .property(let name, let value):
                let node = stack[depth - 1]
                if node != Node.none {
                    if let key = Self.key(tree, name) {
                        table[Int(node)].properties[key] = value
                    } else {
                        Self.count(tree, name, &unread)
                    }
                }
            case .nothing: break
            case .finish: break walk
            }
            offset = next
        }

        var found = try Table<NodePhandle>(capacity: table.count)
        for index in 0..<table.count {
            let property = table[index].properties[Key.phandle]
            if property.length == 4, let value = tree.blob.big32(property.offset) {
                try found.append(NodePhandle(value: value, node: UInt16(index)))
            }
        }
        found.sort { $0.value != $1.value ? $0.value < $1.value : $0.node < $1.node }
        var phandles = try Table<NodePhandle>(capacity: found.count)
        var duplicates = 0
        for index in 0..<found.count {
            if phandles.count > 0, phandles[phandles.count - 1].value == found[index].value {
                duplicates += 1
            } else {
                try phandles.append(found[index])
            }
        }

        // The parents come first, so what they pass down is known.
        for index in 0..<table.count {
            let node = table[index]
            let status = node.properties[Key.status]
            var isDisabled = status.isPresent && !tree.isOkay(status)
            if node.parent != Node.none { isDisabled = isDisabled || table[Int(node.parent)].isDisabled }
            table[index].isDisabled = isDisabled
            table[index].match = Self.match(tree, node.properties[Key.compatible])
        }

        self.tree = copy tree
        self.table = table
        self.phandles = phandles
        self.unread = unread
        self.duplicates = duplicates
        self.isCut = isCut
    }

    private static func key(_ tree: borrowing Tree, _ name: Int) -> Int? {
        for key in 0..<Key.count where tree.isProperty(name, Key.name(key)) { return key }
        // What a phandle was once called.
        return tree.isProperty(name, "linux,phandle") ? Key.phandle : nil
    }

    private static func count(_ tree: borrowing Tree, _ name: Int, _ unread: inout UnreadProperties) {
        guard name >= 0, name < tree.stringsLength,
              let rest = tree.blob.part(tree.stringsStart + name, min(tree.stringsLength - name, 64)) else { return }
        let text = rest.text()
        func ends(_ suffix: StaticString) -> Bool {
            let other = suffix.bytes
            return text.part(text.byteCount - other.byteCount, other.byteCount)?.equals(other) ?? false
        }
        let kind: Int
        if text.starts(with: "pinctrl-") { kind = 6 }
        else if ends("-supply") { kind = 7 }
        else if ends("-gpios") || ends("-gpio") || text.matches("gpios") { kind = 8 }
        else {
            var exact = -1
            for candidate in 0..<UnreadProperties.kinds where text.matches(UnreadProperties.name(candidate)) {
                exact = candidate
            }
            if text.matches("operating-points-v2") { exact = 14 }
            guard exact >= 0 else { return }
            kind = exact
        }
        unread.counts[kind] &+= 1
    }

    private static func match(_ tree: borrowing Tree, _ compatible: Extent) -> Match {
        var at = compatible.offset
        let end = at + compatible.length
        while at < end, let rest = tree.blob.part(at, end - at) {
            let text = rest.text()
            let match = Match.of(text)
            if match != .unknown { return match }
            at += text.byteCount + 1
        }
        return .unknown
    }

    subscript(index: Int) -> Node { table[index] }

    var count: Int { table.count }

    func node(phandle value: UInt32) -> Int? {
        var low = 0, high = phandles.count
        while low < high {
            let middle = (low + high) / 2
            if phandles[middle].value < value { low = middle + 1 } else { high = middle }
        }
        return low < phandles.count && phandles[low].value == value ? Int(phandles[low].node) : nil
    }

    func property(_ node: Int, _ key: Int) -> Extent { table[node].properties[key] }

    /// A property of one cell.
    func cell(_ node: Int, _ key: Int) -> UInt32? {
        let value = property(node, key)
        return value.length == 4 ? tree.blob.big32(value.offset) : nil
    }

    /// `#address-cells` and its relatives: `missing` when there is none, nil above 4.
    func cells(_ node: Int, _ key: Int, missing: Int) -> Int? {
        guard property(node, key).isPresent else { return missing }
        guard let value = cell(node, key), value <= 4 else { return nil }
        return Int(value)
    }

    /// A property as text, up to its first zero.
    @_lifetime(copy self)
    func text(_ node: Int, _ key: Int) -> RawSpan {
        let value = property(node, key)
        return tree.blob.extracting(value.offset..<value.offset + value.length).text()
    }

    @_lifetime(copy self)
    func name(_ node: Int) -> RawSpan {
        let name = table[node].name
        return tree.blob.extracting(name.offset..<name.offset + name.length)
    }

    func parent(_ node: Int) -> Int? {
        let parent = table[node].parent
        return parent == Node.none ? nil : Int(parent)
    }

    func child(of node: Int, named wanted: RawSpan) -> Int? {
        var other: Int?
        for index in node + 1..<count where table[index].parent == UInt16(node) {
            let name = name(index)
            if name.equals(wanted) { return index }
            // Without its unit address, a name means the first node of it.
            if other == nil, name.byte(wanted.byteCount) == 0x40, name.part(0, wanted.byteCount)!.equals(wanted) {
                other = index
            }
        }
        return other
    }

    func child(of node: Int, named wanted: StaticString) -> Int? { child(of: node, named: wanted.bytes) }

    /// The node at a path of names from the root.
    func node(path: RawSpan) -> Int? {
        var node = 0
        var start = 0
        while start < path.byteCount {
            var end = start
            while end < path.byteCount, path.byte(end) != 0x2f { end += 1 }
            if end > start {
                guard let next = child(of: node, named: path.extracting(start..<end)) else { return nil }
                node = next
            }
            start = end + 1
        }
        return node
    }
}

// MARK: From nodes to a description

/// The strings of a property such as `reg-names`, one after another.
private struct NameList {
    var at: Int
    let end: Int
    init(_ property: Extent) {
        at = property.offset
        end = property.offset + property.length
    }

    /// The next, or an empty name when there are no more.
    mutating func next(_ tree: borrowing Tree) -> Name {
        guard at < end, let rest = tree.blob.part(at, end - at) else { return Name() }
        let text = rest.text()
        at += text.byteCount + 1
        return Name(text)
    }
}

extension DeviceTree {
    /// Writes the blob's nodes into `description`.
    static func parse(_ blob: RawSpan, isa: Isa, console: ConsoleSetting?, into description: inout Description)
        throws(Errno) {
        var nodes = try Nodes(try Tree(blob))
        if nodes.isCut { description.fault(.limit) }
        if nodes.duplicates > 0 { description.fault(.duplicatePhandle, detail: UInt64(nodes.duplicates)) }
        description.unread = nodes.unread
        setIdentity(nodes, &description)

        // Blocks are numbered before they are made, as an edge may point ahead.
        let cpus = nodes.child(of: 0, named: "cpus")
        var blocks = 0
        for index in 0..<nodes.count {
            let node = nodes[index]
            let isUnderCpus = cpus != nil && node.parent != Node.none && Int(node.parent) == cpus!
            guard index == 0 || node.properties[Key.compatible].isPresent || isUnderCpus else { continue }
            if blocks < Limits.blocks { nodes.table[index].block = UInt16(blocks) }
            blocks += 1
        }
        for index in 0..<nodes.phandles.count {
            let phandle = nodes.phandles[index]
            let block = nodes[Int(phandle.node)].block
            if block == Node.none { continue }
            if !description.isCounting { try description.phandles.append(Phandle(value: phandle.value, block: block)) }
            description.sizes.phandles += 1
        }

        var firstCpu: Int?
        for index in 0..<nodes.count {
            let node = nodes[index]
            let isUnderCpus = cpus != nil && node.parent != Node.none && Int(node.parent) == cpus!
            guard index == 0 || node.properties[Key.compatible].isPresent || isUnderCpus else { continue }
            var isCpu = false
            if isUnderCpus {
                let name = nodes.name(index)
                isCpu = nodes.text(index, Key.deviceType).matches("cpu") || name.matches("cpu") || name.starts(with: "cpu@")
            }
            if isCpu {
                firstCpu = firstCpu ?? index
                cpu(nodes, index, isa: isa, &description)
            } else {
                block(nodes, index, &description)
            }
        }

        // RISC-V's firmware interface, and its timer, have no node of their own.
        if isa == .riscv64, firstCpu != nil, let cpus {
            let source = SourceReference.node(UInt32(nodes[cpus].offset))
            description.addBlock(.peer(.sbi), name: Name("sbi"), source: source)
            description.addEdge(.bus, .block(0))
            description.addBlock(.timer(.riscvSbi), name: Name("sbi-timer"), source: source)
            description.addEdge(.bus, .block(0))
        }
        clocks(nodes, cpus: cpus, firstCpu: firstCpu, &description)
        self.console(nodes, console, &description)
    }

    private static func setIdentity(_ nodes: borrowing Nodes, _ description: inout Description) {
        description.identity.deviceTreeRoot = Name(nodes.text(0, Key.compatible))
    }

    /// The nearest node above that is a block.
    private static func busParent(_ nodes: borrowing Nodes, _ index: Int) -> UInt16? {
        var at = nodes.parent(index)
        while let node = at {
            if nodes[node].block != Node.none { return nodes[node].block }
            at = nodes.parent(node)
        }
        return nil
    }

    private static func start(_ nodes: borrowing Nodes, _ index: Int, _ kind: BlockKind, _ description: inout Description) {
        let node = nodes[index]
        let name = index == 0 ? Name("/") : Name(nodes.name(index))
        description.addBlock(kind, name: name, source: .node(UInt32(node.offset)), isDisabled: node.isDisabled)
        if index != 0, let parent = busParent(nodes, index) { description.addEdge(.bus, .block(parent)) }
    }

    private static func block(_ nodes: borrowing Nodes, _ index: Int, _ description: inout Description) {
        let match = nodes[index].match
        var isWrong = false
        let kind: BlockKind
        switch match {
        case .unknown: kind = .unknown
        case .bus: kind = .bus
        case .gicV3: kind = .interruptController(.gicV3)
        case .gicIts: kind = .interruptController(.gicIts)
        case .riscvCpu: kind = .interruptController(.riscvCpu)
        case .plic: kind = .interruptController(.plic)
        case .aplic: kind = .interruptController(.aplic)
        case .imsic: kind = .interruptController(.imsic)
        case .armTimer: kind = .timer(.armGeneric)
        case .pl011: kind = .uart(.pl011)
        case .pciHost: kind = .pciHost
        case .ns16550:
            var stride: UInt8 = 1, width: UInt8 = 1
            if nodes.property(index, Key.regShift).isPresent {
                if let shift = nodes.cell(index, Key.regShift), shift <= 6 { stride = 1 << shift } else { isWrong = true }
            }
            if nodes.property(index, Key.regIoWidth).isPresent {
                let value = nodes.cell(index, Key.regIoWidth)
                if value == 1 || value == 2 || value == 4 || value == 8 { width = UInt8(value!) } else { isWrong = true }
            }
            kind = .uart(.ns16550(stride: stride, width: width))
        case .psci:
            let method = nodes.text(index, Key.method)
            if method.matches("smc") {
                kind = .peer(.psci(.smc))
            } else if method.matches("hvc") {
                kind = .peer(.psci(.hvc))
            } else {
                kind = .unknown
                isWrong = true
            }
        }
        // The root is a bus, whatever it calls itself.
        start(nodes, index, index == 0 ? .bus : kind, &description)
        if isWrong { description.wrong(.badProperty) }
        registers(nodes, index, &description)
        interrupts(nodes, index, &description)
        messageInterrupts(nodes, index, &description)
    }

    // MARK: Registers

    private static func registers(_ nodes: borrowing Nodes, _ index: Int, _ description: inout Description) {
        let reg = nodes.property(index, Key.reg)
        guard reg.isPresent, let parent = nodes.parent(index) else { return }
        guard let addressCells = nodes.cells(parent, Key.addressCells, missing: 2),
              let sizeCells = nodes.cells(parent, Key.sizeCells, missing: 1) else {
            return description.wrong(.badRegister)
        }
        // Without a size it is no memory: a device on I²C, say.
        guard sizeCells > 0, addressCells > 0 else { return }
        let entry = (addressCells + sizeCells) * 4
        guard reg.length % entry == 0 else { return description.wrong(.badRegister) }
        var names = NameList(nodes.property(index, Key.regNames))
        var at = reg.offset
        var made = 0
        while at < reg.offset + reg.length {
            guard made <= Limits.rangesPerBlock else { return }
            made += 1
            let name = names.next(nodes.tree)
            guard let address = address(nodes.tree, at, addressCells),
                  let size = address64(nodes.tree, at + addressCells * 4, sizeCells) else {
                return description.wrong(.badRegister)
            }
            at += entry
            if size == 0 { continue }
            switch translate(nodes, index, address, size: size) {
            case .memory(let base): description.addRange(.memory(PhysicalRange(base: Address(base), size: size)), name: name)
            case .none: return
            case .fault: description.wrong(.badRegister, detail: address.low)
            }
        }
    }

    /// An address of up to four cells: the low 64 bits, and what is above them.
    private struct CellAddress {
        var high: UInt64
        var low: UInt64
    }

    private static func address(_ tree: borrowing Tree, _ offset: Int, _ cells: Int) -> CellAddress? {
        var address = CellAddress(high: 0, low: 0)
        for index in 0..<cells {
            guard let cell = tree.blob.big32(offset + index * 4) else { return nil }
            address.high = address.high << 32 | address.low >> 32
            address.low = address.low << 32 | UInt64(cell)
        }
        return address
    }

    /// A number of up to four cells that must fit in 64 bits.
    private static func address64(_ tree: borrowing Tree, _ offset: Int, _ cells: Int) -> UInt64? {
        guard let value = address(tree, offset, cells), value.high == 0 else { return nil }
        return value.low
    }

    private enum Translation {
        case memory(UInt64)
        /// It is no memory address.
        case none
        case fault
    }

    /// Takes an address of the node's `reg` through the `ranges` of each node above it.
    private static func translate(_ nodes: borrowing Nodes, _ index: Int, _ start: CellAddress, size: UInt64) -> Translation {
        var address = start
        var bus = nodes.parent(index)!
        guard var cells = nodes.cells(bus, Key.addressCells, missing: 2) else { return .fault }
        while let above = nodes.parent(bus) {
            let ranges = nodes.property(bus, Key.ranges)
            guard ranges.isPresent else { return .none }
            guard let aboveCells = nodes.cells(above, Key.addressCells, missing: 2), aboveCells > 0 else { return .fault }
            if ranges.length > 0 {
                guard let sizeCells = nodes.cells(bus, Key.sizeCells, missing: 1), sizeCells > 0 else { return .fault }
                let entry = (cells + aboveCells + sizeCells) * 4
                var at = ranges.offset
                var found = false
                for _ in 0..<min(ranges.length / entry, rangesLimit) {
                    guard let child = self.address(nodes.tree, at, cells),
                          let parent = self.address(nodes.tree, at + cells * 4, aboveCells),
                          let length = address64(nodes.tree, at + (cells + aboveCells) * 4, sizeCells) else { return .fault }
                    at += entry
                    // Of PCI's three cells, the first says which space: memory, ports or configuration.
                    let isSameSpace = cells == 3 ? (child.high ^ address.high) & 0x0300_0000 == 0 : child.high == address.high
                    guard isSameSpace, address.low >= child.low else { continue }
                    // As stock: an entry is found by where the registers start. Boards have
                    // ones that are longer than the window they start in.
                    let offset = address.low - child.low
                    guard offset < length else { continue }
                    let (moved, overflow) = parent.low.addingReportingOverflow(offset)
                    guard !overflow else { return .fault }
                    address = CellAddress(high: parent.high, low: moved)
                    found = true
                    break
                }
                guard found else { return .fault }
            }
            cells = aboveCells
            bus = above
        }
        guard cells == 3 || address.high == 0, !address.low.addingReportingOverflow(size).overflow else { return .fault }
        return .memory(address.low)
    }

    // MARK: Interrupts

    private enum Parent {
        /// Given by a phandle that no node has.
        case missing(UInt32)
        case node(Int, phandle: UInt32?)
        case none
    }

    /// Where the node's `interrupts` go.
    private static func interruptParent(_ nodes: borrowing Nodes, _ index: Int) -> Parent {
        var at: Int? = index
        while let node = at {
            if nodes.property(node, Key.interruptParent).isPresent {
                let value = nodes.cell(node, Key.interruptParent) ?? 0
                guard let found = nodes.node(phandle: value) else { return .missing(value) }
                return .node(found, phandle: value)
            }
            at = nodes.parent(node)
        }
        at = nodes.parent(index)
        while let node = at {
            if nodes.property(node, Key.interruptController).isPresent || nodes.property(node, Key.interruptMap).isPresent {
                return .node(node, phandle: nil)
            }
            at = nodes.parent(node)
        }
        return .none
    }

    /// Turns a controller's cells into a line. Nil when they cannot be its cells.
    private static func spec(_ match: Match, _ tree: borrowing Tree, _ offset: Int, _ cells: Int) -> InterruptSpec? {
        var spec = InterruptSpec(number: InterruptSpec.noNumber, trigger: .asIs)
        spec.cellCount = UInt8(cells)
        for index in 0..<cells {
            guard let cell = tree.blob.big32(offset + index * 4) else { return nil }
            spec.cells[index] = cell
        }
        switch match {
        case .gicV3:
            guard cells >= 3 else { return nil }
            let number = spec.cells[1]
            let first: UInt32, count: UInt32
            switch spec.cells[0] {
            case 0: (first, count) = (32, 988)
            case 1: (first, count) = (16, 16)
            case 2: (first, count) = (4096, 1024)
            case 3: (first, count) = (1056, 64)
            default: return nil
            }
            guard number < count else { return nil }
            spec.number = first + number
            spec.trigger = trigger(spec.cells[2])
        case .riscvCpu, .plic:
            guard cells >= 1 else { return nil }
            spec.number = spec.cells[0]
        case .aplic:
            guard cells >= 2 else { return nil }
            spec.number = spec.cells[0]
            spec.trigger = trigger(spec.cells[1])
        default: break
        }
        return spec
    }

    private static func trigger(_ flags: UInt32) -> Trigger {
        switch flags & 15 {
        case 1: .edgeRising
        case 2: .edgeFalling
        case 3: .edgeBoth
        case 4: .levelHigh
        case 8: .levelLow
        default: .asIs
        }
    }

    private static func interrupts(_ nodes: borrowing Nodes, _ index: Int, _ description: inout Description) {
        let extended = nodes.property(index, Key.interruptsExtended)
        let plain = nodes.property(index, Key.interrupts)
        let list = extended.isPresent ? extended : plain
        guard list.isPresent else { return }
        var names = NameList(nodes.property(index, Key.interruptNames))
        let isArmTimer = nodes[index].match == .armTimer && !nodes.property(index, Key.interruptNames).isPresent
        var parent = Parent.none
        if !extended.isPresent { parent = interruptParent(nodes, index) }
        var at = list.offset
        let end = list.offset + list.length
        var entry = 0
        while at < end, entry < Limits.edges {
            if extended.isPresent {
                guard let value = nodes.tree.blob.big32(at), at + 4 <= end else { return description.wrong(.badInterrupt) }
                at += 4
                if let found = nodes.node(phandle: value) { parent = .node(found, phandle: value) }
                else { parent = .missing(value) }
            }
            var name = names.next(nodes.tree)
            if isArmTimer { name = timerName(entry) }
            switch parent {
            case .none: return description.wrong(.badInterrupt)
            case .missing(let value):
                // How many cells it takes is not known, so nor is where the next entry is.
                var spec = InterruptSpec(number: InterruptSpec.noNumber, trigger: .asIs)
                spec.cellCount = 0
                description.addEdge(.interrupt(spec), .phandle(value), index: entry, name: name)
                return
            case .node(let target, let phandle):
                let controller = nodes[target]
                guard nodes.property(target, Key.interruptCells).isPresent,
                      let cells = nodes.cells(target, Key.interruptCells, missing: 0),
                      // Without a phandle, entries of no cells would never end.
                      cells > 0 || extended.isPresent, at + cells * 4 <= end,
                      let spec = spec(controller.match, nodes.tree, at, cells) else {
                    return description.wrong(.badInterrupt)
                }
                at += cells * 4
                let reference: Reference
                if let phandle { reference = .phandle(phandle) }
                else if controller.block != Node.none { reference = .block(controller.block) }
                // A controller that is no block is not there.
                else { reference = .block(.max) }
                description.addEdge(.interrupt(spec), reference, index: entry, name: name)
            }
            entry += 1
        }
    }

    static func timerName(_ index: Int) -> Name {
        switch index {
        case 0: Name("sec-phys")
        case 1: Name("phys")
        case 2: Name("virt")
        case 3: Name("hyp-phys")
        case 4: Name("hyp-virt")
        default: Name()
        }
    }

    private static func messageInterrupts(_ nodes: borrowing Nodes, _ index: Int, _ description: inout Description) {
        let list = nodes.property(index, Key.msiParent)
        guard list.isPresent else { return }
        var at = list.offset
        let end = list.offset + list.length
        var entry = 0
        while at < end, entry < Limits.edges {
            guard at + 4 <= end, let value = nodes.tree.blob.big32(at) else { return description.wrong(.badProperty) }
            at += 4
            description.addEdge(.messageInterrupts, .phandle(value), index: entry)
            guard let target = nodes.node(phandle: value) else { return }
            guard let cells = nodes.cells(target, Key.msiCells, missing: 0), at + cells * 4 <= end else {
                return description.wrong(.badProperty)
            }
            at += cells * 4
            entry += 1
        }
    }

    // MARK: CPUs

    private static func cpu(_ nodes: borrowing Nodes, _ index: Int, isa: Isa, _ description: inout Description) {
        let cpus = nodes.parent(index)!
        var hardwareId: UInt64 = 0
        var isWrong = true
        let reg = nodes.property(index, Key.reg)
        if let cells = nodes.cells(cpus, Key.addressCells, missing: 2), cells == 1 || cells == 2, reg.length >= cells * 4,
           let id = nodes.tree.number(reg.offset, cells: cells) {
            hardwareId = id
            isWrong = false
        }
        if isa == .arm64 { hardwareId &= 0xff_00ff_ffff }
        var canStart = !nodes[index].isDisabled
        var isStartedByPeer = false
        var features = RiscvFeatures.none
        switch isa {
        case .riscv64:
            features = self.features(nodes, index)
            // A hart with no address translation cannot run us.
            let mmu = nodes.text(index, Key.mmuType)
            if mmu.byteCount == 0 || mmu.matches("riscv,none") { canStart = false }
            isStartedByPeer = canStart
        case .arm64:
            var method = nodes.property(index, Key.enableMethod).isPresent ? index : cpus
            if !nodes.property(method, Key.enableMethod).isPresent { method = index }
            isStartedByPeer = canStart && nodes.text(method, Key.enableMethod).matches("psci")
            canStart = isStartedByPeer
        case .amd64: break
        }
        let cpu = CpuDescription(hardwareId: hardwareId, canStart: canStart, firmwareId: 0, features: features)
        start(nodes, index, .cpu(cpu), &description)
        if isWrong { description.wrong(.badRegister) }
        if isStartedByPeer { description.addEdge(.startedBy, .peer) }
        interrupts(nodes, index, &description)
    }

    private static func features(_ nodes: borrowing Nodes, _ index: Int) -> RiscvFeatures {
        var features = RiscvFeatures.none
        let list = nodes.property(index, Key.isaExtensions)
        if list.isPresent {
            var at = list.offset
            while at < list.offset + list.length, let rest = nodes.tree.blob.part(at, list.offset + list.length - at) {
                let text = rest.text()
                features = features | feature(text)
                at += text.byteCount + 1
            }
            return features
        }
        // "rv64imafdc_zicbom_sstc": single letters, then names that "_" separates.
        let isa = nodes.text(index, Key.isa)
        guard isa.starts(with: "rv64") || isa.starts(with: "rv32") else { return features }
        var at = 4
        while at < isa.byteCount, let letter = isa.byte(at), letter != 0x5f, letter != 0x7a, letter != 0x73, letter != 0x78 {
            if letter == 0x67 {  // "g"
                features = features | .i | .m | .a | .f | .d | .zicsr | .zifencei
            } else {
                features = features | feature(isa.extracting(at..<at + 1))
            }
            at += 1
        }
        while at < isa.byteCount {
            var end = at
            while end < isa.byteCount, isa.byte(end) != 0x5f { end += 1 }
            if end > at { features = features | feature(isa.extracting(at..<end)) }
            at = end + 1
        }
        return features
    }

    private static func feature(_ name: RawSpan) -> RiscvFeatures {
        if name.matches("i") { return .i }
        if name.matches("m") { return .m }
        if name.matches("a") { return .a }
        if name.matches("f") { return .f }
        if name.matches("d") { return .d }
        if name.matches("c") { return .c }
        if name.matches("v") { return .v }
        if name.matches("h") { return .h }
        if name.matches("zicbom") { return .zicbom }
        if name.matches("zicboz") { return .zicboz }
        if name.matches("zicsr") { return .zicsr }
        if name.matches("zifencei") { return .zifencei }
        if name.matches("zba") { return .zba }
        if name.matches("zbb") { return .zbb }
        if name.matches("zbs") { return .zbs }
        if name.matches("sstc") { return .sstc }
        if name.matches("ssaia") { return .ssaia }
        if name.matches("svpbmt") { return .svpbmt }
        if name.matches("svnapot") { return .svnapot }
        if name.matches("svinval") { return .svinval }
        if name.matches("sscofpmf") { return .sscofpmf }
        return .none
    }

    // MARK: Clocks and the console

    private static func clocks(_ nodes: borrowing Nodes, cpus: Int?, firstCpu: Int?, _ description: inout Description) {
        func frequency(_ node: Int?, _ key: Int) -> UInt64? {
            guard let node else { return nil }
            let value = nodes.property(node, key)
            return value.length == 4 || value.length == 8 ? nodes.tree.number(value.offset, cells: value.length / 4) : nil
        }
        description.clocks.timebase = frequency(cpus, Key.timebaseFrequency) ?? frequency(firstCpu, Key.timebaseFrequency)
        for index in 0..<nodes.count where nodes[index].match == .armTimer && !nodes[index].isDisabled {
            description.clocks.armTimer = frequency(index, Key.clockFrequency)
            break
        }
    }

    /// The loader's setting counts, and otherwise `/chosen/stdout-path`.
    private static func console(_ nodes: borrowing Nodes, _ setting: ConsoleSetting?, _ description: inout Description) {
        if let setting, let range = setting.range {
            if let found = description.uart(at: setting.address, isPorts: setting.isPorts) {
                description.console = found
                return
            }
            description.console = description.addBlock(.uart(setting.kind), name: Name("console"), source: .loader)
            description.addEdge(.bus, .block(0))
            description.addRange(range)
            return
        }
        // A setting with registers that do not fit: said, and the tree's choice stands.
        if setting != nil { description.fault(.badConsole) }
        guard let chosen = nodes.child(of: 0, named: "chosen") else { return }
        var path = nodes.text(chosen, Key.stdoutPath)
        var end = 0
        while end < path.byteCount, path.byte(end) != 0x3a { end += 1 }
        path = path.extracting(first: end)
        if path.byteCount == 0 { return }
        var found: Int?
        if path.byte(0) == 0x2f {
            found = nodes.node(path: path)
        } else if let aliases = nodes.child(of: 0, named: "aliases"),
                  let target = property(nodes.tree, of: nodes[aliases].offset, named: path) {
            found = nodes.node(path: nodes.tree.blob.extracting(target.offset..<target.offset + target.length).text())
        }
        if let found, nodes[found].block != Node.none { description.console = Int(nodes[found].block) }
        else { description.fault(.badConsole) }
    }

    /// A property of any name, of the node that begins at `offset`.
    private static func property(_ tree: borrowing Tree, of offset: Int, named wanted: RawSpan) -> Extent? {
        do throws(Errno) {
            var at = try tree.token(at: offset).1
            while true {
                let (token, next) = try tree.token(at: at)
                at = next
                switch token {
                case .property(let name, let value):
                    if name >= 0, name < tree.stringsLength - wanted.byteCount,
                       tree.blob.part(tree.stringsStart + name, wanted.byteCount)?.equals(wanted) == true,
                       tree.blob.byte(tree.stringsStart + name + wanted.byteCount) == 0 {
                        return value
                    }
                case .nothing: continue
                default: return nil
                }
            }
        } catch {
            return nil
        }
    }
}
