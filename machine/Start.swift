// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

// What "started" means. A block is started when its driver's `start` has returned, and
// every block with an edge to it may use it: a controller's lines can be enabled, a timer
// armed, a UART's bytes come out.

public enum StartState: Equatable {
    case described
    case disabled
    /// Described wrongly.
    case wrong
    /// A block it needs has not started. When that one failed, for good.
    case waiting(on: BlockId)
    case starting
    case started
    case failed(Errno)
    case noDriver

    /// One word: the case in the low byte, and what it carries above.
    var word: UInt32 {
        switch self {
        case .described: 0
        case .disabled: 1
        case .wrong: 2
        case .waiting(let block): 3 | UInt32(block.index) << 8
        case .starting: 4
        case .started: 5
        case .failed(let error): 6 | UInt32(truncatingIfNeeded: error.rawValue) << 8
        case .noDriver: 7
        }
    }

    init(word: UInt32) {
        switch word & 0xff {
        case 0: self = .described
        case 1: self = .disabled
        case 2: self = .wrong
        case 3: self = .waiting(on: BlockId(UInt16(truncatingIfNeeded: word >> 8)))
        case 4: self = .starting
        case 5: self = .started
        case 6: self = .failed(Errno(rawValue: Int32(truncatingIfNeeded: word >> 8)) ?? .EIO)
        default: self = .noDriver
        }
    }
}

/// The state of each block, beside the graph.
public struct StartStates: ~Copyable {
    private let words: Table<Atomic<UInt32>>

    init(_ graph: borrowing Graph) throws(Errno) {
        var words = try Table<Atomic<UInt32>>(capacity: graph.count)
        for place in 0..<graph.count {
            let block = graph.blocks[place]
            let state: StartState = block.isDisabled ? .disabled : block.isWrong ? .wrong : .described
            try words.append(Atomic(state.word))
        }
        self.words = words
    }

    public func state(of block: BlockId) -> StartState {
        // Acquiring: what the driver did before it said "started" is seen.
        StartState(word: words[block.place].load(ordering: .acquiring))
    }

    private func set(_ block: BlockId, _ state: StartState) {
        // Releasing: pairs with `state`.
        words[block.place].store(state.word, ordering: .releasing)
    }

    /// Whether `edge` of `source` lets the source start.
    private func allows(_ edge: Edge, from source: BlockId, _ graph: borrowing Graph) -> Bool {
        if edge.to == source { return true }
        let target = graph.block(edge.to)
        switch target.kind {
        case .bus, .cpu: return true
        default: break
        }
        // A disabled block is absent: a PLIC keeps a place for a context whose hart is off.
        if target.isDisabled { return true }
        let state = state(of: edge.to)
        if case .interrupt = edge.kind {
            // Without that interrupt.
            if state == .noDriver || target.kind == .unknown { return true }
        }
        return state == .started
    }

    /// Whether the interrupt that `edge` of `source` names can be used, once `source` has
    /// begun to start.
    public func isConnected(_ edge: Edge, from source: BlockId, in graph: borrowing Graph) -> Bool {
        guard case .interrupt = edge.kind else { return false }
        let target = graph.block(edge.to)
        if target.isDisabled || target.kind == .unknown { return false }
        return edge.to == source || state(of: edge.to) == .started
    }

    /// Takes a block that has not started to `starting`, if every block that it needs is
    /// started, and returns its state. With `.starting` the caller runs the driver, and then
    /// says `started` or `failed`.
    @discardableResult
    public func begin(_ block: BlockId, in graph: borrowing Graph) -> StartState {
        let old = state(of: block)
        switch old {
        case .described, .waiting: break
        default: return old
        }
        let edges = graph.edges(of: block)
        var next = StartState.starting
        for index in 0..<edges.count where !allows(edges[index], from: block, graph) {
            next = .waiting(on: edges[index].to)
            break
        }
        // Another CPU may be doing the same: one of them wins.
        let (exchanged, current) = words[block.place].compareExchange(expected: old.word, desired: next.word,
                                                                      ordering: .acquiringAndReleasing)
        if !exchanged {
            let state = StartState(word: current)
            return state == .starting ? .described : state
        }
        if next == .starting {
            for index in 0..<edges.count {
                let edge = edges[index]
                guard case .interrupt = edge.kind, !isConnected(edge, from: block, in: graph),
                      !graph.block(edge.to).isDisabled else { continue }
                let source = graph.name(graph.block(block).name), target = graph.name(graph.block(edge.to).name)
                log("\(source): starts without interrupt \(edge.index), of \(target)")
            }
        }
        return next
    }

    public func started(_ block: BlockId) { set(block, .started) }
    public func failed(_ block: BlockId, _ error: Errno) { set(block, .failed(error)) }

    /// For a block that nothing here can start.
    public func noDriver(_ block: BlockId) {
        switch state(of: block) {
        case .described, .waiting: set(block, .noDriver)
        default: break
        }
    }
}

/// The blocks in an order that respects the edges, and by the table's order otherwise, so
/// it is the same at each boot.
public struct StartOrder: ~Copyable {
    private var order: Table<BlockId>

    public var count: Int { order.count }
    public func block(_ index: Int) -> BlockId { order[index] }

    /// `component` is each block's strongly connected part: the edges inside one are a cycle.
    init(_ graph: borrowing Graph, _ component: borrowing Table<UInt16>) throws(Errno) {
        func isOrdered(_ source: BlockId, _ edge: Edge) -> Bool {
            graph.mustStartFirst(edge, from: source) && component[source.place] != component[edge.to.place]
        }
        let count = graph.count
        var needs = try filled(count, UInt32(0))
        let waiting = try Reverse(graph.blocks, graph.edges, isOrdered)
        for index in 0..<waiting.sources.count { needs[waiting.sources[index].place] += 1 }

        var ready = try Heap(capacity: count)
        for place in 0..<count where needs[place] == 0 { try ready.insert(UInt16(place)) }
        var order = try Table<BlockId>(capacity: count)
        while let place = ready.takeSmallest() {
            try order.append(BlockId(place))
            for index in Int(waiting.starts[Int(place)])..<Int(waiting.starts[Int(place) + 1]) {
                let source = waiting.sources[index].place
                needs[source] -= 1
                if needs[source] == 0 { try ready.insert(UInt16(source)) }
            }
        }
        self.order = order
    }
}

/// A binary heap, smallest first.
private struct Heap: ~Copyable {
    var table: Table<UInt16>

    init(capacity: Int) throws(Errno) { table = try Table(capacity: capacity) }

    mutating func insert(_ value: UInt16) throws(Errno) {
        try table.append(value)
        var at = table.count - 1
        while at > 0, table[(at - 1) / 2] > value {
            table[at] = table[(at - 1) / 2]
            at = (at - 1) / 2
        }
        table[at] = value
    }

    mutating func takeSmallest() -> UInt16? {
        guard let last = table.popLast() else { return nil }
        if table.count == 0 { return last }
        let smallest = table[0]
        var at = 0
        while true {
            var child = 2 * at + 1
            if child >= table.count { break }
            if child + 1 < table.count, table[child + 1] < table[child] { child += 1 }
            if table[child] >= last { break }
            table[at] = table[child]
            at = child
        }
        table[at] = last
        return smallest
    }
}
