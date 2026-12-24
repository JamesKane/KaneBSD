// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// From description to graph, with all faults.

/// The machine: the graph, what is wrong with it, what has started, and in which order to
/// start it.
public struct Resolved: ~Copyable {
    public let graph: Graph
    public let faults: FaultList
    public let states: StartStates
    public let order: StartOrder
    /// ACPI described it, not a devicetree.
    public let isAcpi: Bool
}

private enum Firmware: Equatable { case acpi, deviceTree }

/// Reads what firmware says of the machine, and resolves it.
///
/// `bootCpu` is the hardware id that L1 reads from the running CPU, or on riscv64 the
/// loader's record of the boot hart. `rsdp`, `console` and `order` are the loader's
/// settings `acpi.rsdp`, `hw.uart.console` and `kern.cfg.order`.
///
/// `ENXIO` when there is no description, `ENOMEM` when there is no memory for the tables.
/// With `faults.isFatal` the machine cannot run.
public func resolveMachine<Memory: FirmwareMemory & ~Copyable>(
    isa: Isa, bootCpu: UInt64, rsdp: Address<Physical>?, console: RawSpan?, order: RawSpan?, deviceTree: RawSpan?,
    memory: borrowing Memory) throws(Errno) -> Resolved {
    let table: [0 of CorrectionEntry] = []
    return try resolveMachine(isa: isa, bootCpu: bootCpu, rsdp: rsdp, console: console, order: order,
                              deviceTree: deviceTree, memory: memory, corrections: table.span)
}

/// The same, with a table of corrections that a test gives.
func resolveMachine<Memory: FirmwareMemory & ~Copyable>(
    isa: Isa, bootCpu: UInt64, rsdp: Address<Physical>?, console: RawSpan?, order: RawSpan?, deviceTree: RawSpan?,
    memory: borrowing Memory, corrections: Span<CorrectionEntry>) throws(Errno) -> Resolved {
    var setting: ConsoleSetting?
    var isConsoleBad = false
    if let console {
        setting = ConsoleSetting(console)
        // An empty setting is none.
        isConsoleBad = setting == nil && console.byteCount > 0
    }

    var sources = InlineArray<2, Firmware?>(repeating: nil)
    switch isa {
    case .amd64: sources[0] = .acpi
    case .riscv64: sources[0] = .deviceTree
    case .arm64:
        // As stock: `kern.cfg.order` names what is preferred, and ACPI otherwise is.
        sources = [.acpi, .deviceTree]
        if let order {
            var start = 0
            while start < order.byteCount {
                var end = start
                while end < order.byteCount, order.byte(end) != 0x2c { end += 1 }
                let word = order.extracting(start..<end)
                if word.matches("fdt") { sources = [.deviceTree, .acpi] }
                if word.matches("fdt") || word.matches("acpi") { break }
                start = end + 1
            }
        }
    }

    var refused: Firmware?
    for index in 0..<2 {
        guard let source = sources[index] else { continue }
        var sizes: Sizes
        switch source {
        case .acpi:
            guard let rsdp else { continue }
            var count = try Description()
            guard try Acpi.parse(memory, rsdp: rsdp.rawValue, isa: isa, console: setting, into: &count) else {
                log("machine: ACPI refused")
                refused = .acpi
                continue
            }
            sizes = count.sizes
        case .deviceTree:
            guard let deviceTree else { continue }
            var count = try Description()
            do throws(Errno) {
                try DeviceTree.parse(deviceTree, isa: isa, console: setting, into: &count)
            } catch {
                if error == .ENOMEM { throw error }
                log("machine: devicetree refused")
                refused = .deviceTree
                continue
            }
            sizes = count.sizes
        }
        var description = try Description(sizes)
        if let refused { description.fault(refused == .acpi ? .badAcpi : .badDeviceTree) }
        if isConsoleBad { description.fault(.badConsole) }
        switch source {
        case .acpi:
            guard let rsdp,
                  try Acpi.parse(memory, rsdp: rsdp.rawValue, isa: isa, console: setting, into: &description) else {
                throw .ENXIO
            }
        case .deviceTree:
            guard let deviceTree else { throw .ENXIO }
            try DeviceTree.parse(deviceTree, isa: isa, console: setting, into: &description)
        }
        apply(corrections, to: &description)
        return try resolve(description, isa: isa, bootCpu: bootCpu, isAcpi: source == .acpi)
    }
    throw .ENXIO
}

/// A table of `count` copies of `value`.
func filled<Element: BitwiseCopyable>(_ count: Int, _ value: Element) throws(Errno) -> Table<Element> {
    var table = try Table<Element>(capacity: count)
    for _ in 0..<count { try table.append(value) }
    return table
}

/// For each target, the sources of the edges that `isWanted` chooses: where each target's
/// begin in `sources`, and one more.
struct Reverse: ~Copyable {
    let starts: Table<UInt32>
    let sources: Table<BlockId>

    init(_ blocks: borrowing Table<Block>, _ edges: borrowing Table<Edge>,
         _ isWanted: (BlockId, Edge) -> Bool) throws(Errno) {
        var starts = try filled(blocks.count + 1, UInt32(0))
        var total = 0
        for place in 0..<blocks.count {
            let block = blocks[place]
            for index in Int(block.firstEdge)..<Int(block.firstEdge) + Int(block.edgeCount) {
                let edge = edges[index]
                if isWanted(BlockId(UInt16(place)), edge) {
                    starts[edge.to.place] += 1
                    total += 1
                }
            }
        }
        // Each start first says where the target's end is, and filling takes it back.
        var sum: UInt32 = 0
        for place in 0..<starts.count {
            sum += starts[place]
            starts[place] = sum
        }
        var sources = try filled(total, BlockId(0))
        var place = blocks.count
        while place > 0 {
            place -= 1
            let block = blocks[place]
            var index = Int(block.firstEdge) + Int(block.edgeCount)
            while index > Int(block.firstEdge) {
                index -= 1
                let edge = edges[index]
                if isWanted(BlockId(UInt16(place)), edge) {
                    starts[edge.to.place] -= 1
                    sources[Int(starts[edge.to.place])] = BlockId(UInt16(place))
                }
            }
        }
        self.starts = starts
        self.sources = sources
    }
}

private struct Keyed: BitwiseCopyable {
    var key: UInt64
    var block: UInt16
}

private struct Span64: BitwiseCopyable {
    var base: UInt64
    var last: UInt64
    var block: UInt16
}

private func resolve(_ description: consuming Description, isa: Isa, bootCpu: UInt64, isAcpi: Bool)
    throws(Errno) -> Resolved {
    let count = description.blocks.count
    var faults = try FaultList(capacity: FaultList.limit)
    // The parsers' faults are of blocks of the description, renumbered below.
    var removed = UInt16.max

    // The same CPU twice: the second and later are left out, and what points at them points
    // at the first.
    var cpus = try Table<Keyed>(capacity: count)
    for place in 0..<count {
        if case .cpu(let cpu) = description.blocks[place].kind {
            try cpus.append(Keyed(key: cpu.hardwareId, block: UInt16(place)))
        }
    }
    cpus.sort { $0.key != $1.key ? $0.key < $1.key : $0.block < $1.block }
    var copyOf = try filled(count, UInt16.max)
    if cpus.count > 1 {
        var first = cpus[0]
        for index in 1..<cpus.count {
            if cpus[index].key == first.key { copyOf[Int(cpus[index].block)] = first.block }
            else { first = cpus[index] }
        }
    }
    var map = try filled(count, UInt16(0))
    var kept = 0
    for place in 0..<count {
        if copyOf[place] != .max {
            map[place] = map[Int(copyOf[place])]
            removed = map[place]
            faults.add(.duplicateCpu, block: BlockId(removed), source: description.blocks[place].source)
        } else {
            map[place] = UInt16(kept)
            kept += 1
        }
    }
    for index in 0..<description.faults.count {
        var fault = description.faults[index]
        if let block = fault.block, block.place < count { fault.block = BlockId(map[block.place]) }
        faults.add(fault)
    }

    // What a reference can be to besides a block or a phandle.
    var controllers = try Table<Keyed>(capacity: count)
    var peer: Int?
    for place in 0..<count {
        switch description.blocks[place].kind {
        case .interruptController(.ioApic(let base)): try controllers.append(Keyed(key: UInt64(base), block: UInt16(place)))
        case .peer: peer = peer ?? place
        default: break
        }
    }
    controllers.sort { $0.key != $1.key ? $0.key < $1.key : $0.block < $1.block }

    func target(_ reference: Reference) -> Int? {
        switch reference {
        case .block(let place): return Int(place) < count ? Int(place) : nil
        case .phandle(let value):
            var low = 0, high = description.phandles.count
            while low < high {
                let middle = (low + high) / 2
                if description.phandles[middle].value < value { low = middle + 1 } else { high = middle }
            }
            guard low < description.phandles.count, description.phandles[low].value == value else { return nil }
            return Int(description.phandles[low].block)
        case .line(let line):
            if isa != .amd64 { return description.distributor }
            // The I/O APIC with the highest base that is not above the line.
            var low = 0, high = controllers.count
            while low < high {
                let middle = (low + high) / 2
                if controllers[middle].key <= line { low = middle + 1 } else { high = middle }
            }
            return low > 0 ? Int(controllers[low - 1].block) : nil
        case .peer: return peer
        }
    }

    var blocks = try Table<Block>(capacity: kept)
    var edges = try Table<Edge>(capacity: description.edges.count)
    for place in 0..<count where copyOf[place] == .max {
        let described = description.blocks[place]
        var isWrong = described.isWrong
        let first = edges.count
        for index in Int(described.firstEdge)..<Int(described.firstEdge) + Int(described.edgeCount) {
            let edge = description.edges[index]
            guard let to = target(edge.target) else {
                if !isWrong { faults.add(.danglingReference, block: BlockId(map[place]), source: described.source) }
                isWrong = true
                continue
            }
            try edges.append(Edge(kind: edge.kind, to: BlockId(map[to]), index: edge.index, name: edge.name))
        }
        try blocks.append(Block(kind: described.kind, firstRange: described.firstRange, rangeCount: described.rangeCount,
                                firstEdge: UInt16(first), edgeCount: UInt16(edges.count - first),
                                isDisabled: described.isDisabled, isWrong: isWrong, source: described.source,
                                name: described.name))
    }

    // The CPUs: the one that booted first, and then by place.
    var cpuTable = try Table<BlockId>(capacity: cpus.count)
    var boot: BlockId?
    for place in 0..<blocks.count {
        if case .cpu(let cpu) = blocks[place].kind, cpu.hardwareId == bootCpu { boot = BlockId(UInt16(place)) }
    }
    if let boot { try cpuTable.append(boot) }
    else { faults.add(.bootCpuMissing, detail: bootCpu) }
    for place in 0..<blocks.count {
        if case .cpu = blocks[place].kind, place != boot?.place { try cpuTable.append(BlockId(UInt16(place))) }
    }

    let console = description.console.map { BlockId(map[$0]) }
    let clocks = description.clocks
    let legacyLines = description.legacyLines
    let hasLegacy = description.hasLegacyControllers
    let unread = description.unread

    let dependents = try Reverse(blocks, edges) { _, _ in true }
    var graph = Graph(blocks: blocks, edges: edges, ranges: description.ranges, names: description.names,
                      dependentStarts: dependents.starts, dependentTable: dependents.sources, cpuTable: cpuTable,
                      nonMaskableTable: description.nonMaskable, console: console, clocks: clocks,
                      legacyLines: legacyLines, hasLegacyControllers: hasLegacy, unread: unread)

    let component = try markCycles(&graph, &faults)
    try findOverlaps(graph, &faults)

    var hasController = false, hasTimer = false
    for place in 0..<graph.blocks.count where !graph.blocks[place].isDisabled {
        switch graph.blocks[place].kind {
        case .interruptController: hasController = true
        // The power-management timer cannot interrupt.
        case .timer(let kind): if case .acpiPowerManagement = kind {} else { hasTimer = true }
        default: break
        }
    }
    if !hasController { faults.add(.noInterruptController) }
    if !hasTimer { faults.add(.noTimer) }

    let order = try StartOrder(graph, component)
    let states = try StartStates(graph)
    return Resolved(graph: graph, faults: faults, states: states, order: order, isAcpi: isAcpi)
}

/// Tarjan's algorithm, without recursion. Marks the blocks of each strongly connected part
/// of more than one, over the edges whose targets must start first. Returns each block's part.
private func markCycles(_ graph: inout Graph, _ faults: inout FaultList) throws(Errno) -> Table<UInt16> {
    let count = graph.blocks.count
    var component = try filled(count, UInt16.max)
    var number = try filled(count, UInt32(0))  // 0: not seen
    var low = try filled(count, UInt32(0))
    var stack = try Table<UInt16>(capacity: count)
    /// The path being walked, and the next edge of each block on it.
    var path = try Table<UInt16>(capacity: count)
    var next = try filled(count, UInt16(0))
    var seen: UInt32 = 0
    var parts: UInt16 = 0
    for root in 0..<count where number[root] == 0 {
        try path.append(UInt16(root))
        while path.count > 0 {
            let place = Int(path[path.count - 1])
            if number[place] == 0 {
                seen += 1
                number[place] = seen
                low[place] = seen
                try stack.append(UInt16(place))
            }
            let block = graph.blocks[place]
            if next[place] < block.edgeCount {
                let edge = graph.edges[Int(block.firstEdge) + Int(next[place])]
                next[place] += 1
                guard graph.mustStartFirst(edge, from: BlockId(UInt16(place))) else { continue }
                let to = edge.to.place
                if number[to] == 0 {
                    try path.append(UInt16(to))
                } else if component[to] == .max {  // still on the stack
                    low[place] = min(low[place], number[to])
                }
                continue
            }
            _ = path.popLast()
            if path.count > 0 {
                let above = Int(path[path.count - 1])
                low[above] = min(low[above], low[place])
            }
            guard low[place] == number[place] else { continue }
            let isCycle = stack[stack.count - 1] != UInt16(place)
            while let member = stack.popLast() {
                component[Int(member)] = parts
                if isCycle { graph.blocks[Int(member)].isWrong = true }
                if member == UInt16(place) { break }
            }
            parts += 1
        }
    }
    // A fault for each, in the order of the table.
    var sizes = try filled(Int(parts), UInt32(0))
    for place in 0..<count { sizes[Int(component[place])] += 1 }
    for place in 0..<count where sizes[Int(component[place])] > 1 {
        faults.add(.cycle, block: BlockId(UInt16(place)), source: graph.blocks[place].source)
    }
    return component
}

/// Whether `above` is a bus that `block` is on, however far up.
private func isOnBus(_ graph: borrowing Graph, _ block: BlockId, _ above: BlockId) -> Bool {
    var at = block
    for _ in 0..<64 {
        guard let parent = graph.parent(of: at) else { return false }
        if parent == above { return true }
        at = parent
    }
    return false
}

private func findOverlaps(_ graph: borrowing Graph, _ faults: inout FaultList) throws(Errno) {
    var spans = try Table<Span64>(capacity: graph.ranges.count)
    for place in 0..<graph.blocks.count where !graph.blocks[place].isDisabled {
        let ranges = graph.ranges(of: BlockId(UInt16(place)))
        for index in 0..<ranges.count {
            guard case .memory(let memory) = ranges[index].range else { continue }
            try spans.append(Span64(base: memory.base.rawValue, last: memory.base.rawValue + (memory.size - 1),
                                    block: UInt16(place)))
        }
    }
    spans.sort { $0.base != $1.base ? $0.base < $1.base : $0.block < $1.block }
    // Bounded: ranges that all overlap would be compared for a long time.
    var comparisons = 0, found = 0
    for one in 0..<spans.count {
        var other = one + 1
        while other < spans.count, spans[other].base <= spans[one].last {
            comparisons += 1
            if comparisons > 100_000 || found >= 64 { return faults.add(.limit) }
            let first = BlockId(min(spans[one].block, spans[other].block))
            let second = BlockId(max(spans[one].block, spans[other].block))
            if first != second, !isOnBus(graph, first, second), !isOnBus(graph, second, first) {
                found += 1
                faults.add(.overlap, block: first, other: second, source: graph.blocks[first.place].source,
                           detail: spans[other].base)
            }
            other += 1
        }
    }
}
