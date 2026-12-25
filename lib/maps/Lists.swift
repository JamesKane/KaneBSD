// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Nodes chained by their right links, which the list owns. Putting one in or taking one
/// out needs no memory.
struct NodeList<Entry: ~Copyable>: ~Copyable {
    private var head = Link<Entry>.none
    private var tail = Link<Entry>.none
    private(set) var count = 0

    mutating func append(_ link: Link<Entry>) {
        link.node.left = .none
        link.node.right = .none
        link.node.parent = .none
        if tail.exists { tail.node.right = link } else { head = link }
        tail = link
        count += 1
    }

    /// The caller owns the node from here on.
    mutating func popFirst() -> Link<Entry>? {
        if !head.exists { return nil }
        let link = head
        head = link.node.right
        if !head.exists { tail = .none }
        link.node.right = .none
        count -= 1
        return link
    }

    borrowing func forEach<E: Error>(_ body: (borrowing Node<Entry>) throws(E) -> Void) throws(E) {
        var link = head
        while link.exists {
            try body(link.node)
            link = link.node.right
        }
    }

    deinit {
        // One at a time: a list may be long.
        var link = head
        while link.exists {
            let next = link.node.right
            link.free()
            link = next
        }
    }
}

/// Memory for the entries that one change of a map may add, taken before it begins, so
/// that no change fails half-way. An `insert` needs one, a `split` one, a `cut` and a
/// `changeEntries` two, and three do for a `cut` and then an `insert`. What is not used is
/// given back when this is dropped.
public struct SpareNodes<Entry: MapEntry & ~Copyable>: ~Copyable {
    public static var limit: Int { 3 }
    private var list: NodeList<Entry>

    /// `ENOMEM` when there is no memory for `count` of them.
    public init(_ count: Int = 3) throws(Errno) {
        guard count >= 0, count <= Self.limit else { panic("spare nodes: \(count) of at most \(Self.limit)") }
        var list = NodeList<Entry>()
        for _ in 0..<count { list.append(try Link.make()) }
        self.list = list
    }

    public var count: Int { list.count }

    /// Panics when there are fewer than the change may need, whether or not it would use
    /// them this time.
    func require(_ number: Int) {
        guard list.count >= number else { panic("entry map: \(list.count) spare nodes, and \(number) may be needed") }
    }

    mutating func take() -> Link<Entry> {
        guard let link = list.popFirst() else { panic("entry map: no spare node left") }
        return link
    }
}

/// An entry that a `cut` has taken out of a map, with the pages that it had.
@frozen public struct RemovedEntry<Entry: ~Copyable>: ~Copyable {
    public let pages: PageSpan
    public let entry: Entry
}

/// The entries that were cut out of a map, in the order in which they were cut. Each cut
/// adds them by address. The caller ends them when it can, one at a time. Those that are
/// left are ended when the list is.
public struct RemovedEntries<Entry: MapEntry & ~Copyable>: ~Copyable {
    var list = NodeList<Entry>()

    public init() {}

    public var count: Int { list.count }
    public var isEmpty: Bool { list.count == 0 }

    public borrowing func forEach<E: Error>(_ body: (PageSpan, borrowing Entry) throws(E) -> Void) throws(E) {
        try list.forEach { (node: borrowing Node<Entry>) throws(E) in
            try body(PageSpan(first: node.first, end: node.end), node.entry!)
        }
    }

    public mutating func popFirst() -> RemovedEntry<Entry>? {
        guard let link = list.popFirst() else { return nil }
        let pages = PageSpan(first: link.node.first, end: link.node.end)
        let entry = link.node.entry.take()!
        link.free()
        return RemovedEntry(pages: pages, entry: entry)
    }
}

/// The entries that a neighbour has taken over in a join. Their pages are still mapped, so
/// they are not those of `RemovedEntries`, and have no pages here: all that is left to do
/// is to end them.
public struct JoinedEntries<Entry: MapEntry & ~Copyable>: ~Copyable {
    var list = NodeList<Entry>()

    public init() {}

    public var count: Int { list.count }
    public var isEmpty: Bool { list.count == 0 }

    public mutating func popFirst() -> Entry? {
        guard let link = list.popFirst() else { return nil }
        let entry = link.node.entry.take()!
        link.free()
        return entry
    }
}
