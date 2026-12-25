// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

// The kernel's `PageSlots` (docs/lld/address-spaces.md, The parts): a radix tree with 64
// slots to a node. It is as high as the highest page that has had a place needs, so a small
// object has one node. The object's lock guards it.

/// Where the nodes of a `PageIndex` come from: `PageNode.bytes` bytes each, aligned to 8.
public protocol PageNodes {
    /// The address of a node, with any contents. 0 when there is none.
    func take() -> UInt64
    func give(_ node: UInt64)
}

public enum PageNode {
    public static var slots: Int { 64 }
    public static var bytes: Int { slots * 8 }
    /// Pages are below this.
    public static var pageLimit: UInt64 { 1 << 52 }
    static var bits: Int { 6 }
    /// Levels of a tree that reaches every page: 9 of 6 bits.
    static var levels: Int { 9 }
}

/// A node of the lowest level has a `PageSlot` in each word, and one above has the address
/// of a node below, or 0. So a node of zeros is one of empty slots.
public struct PageIndex<Nodes: PageNodes>: PageSlots, ~Copyable {
    private let nodes: Nodes
    private let root = Atomic<UInt64>(0)
    /// How many levels there are. 0: no node.
    private let height = Atomic<UInt64>(0)

    public init(_ nodes: Nodes) { self.nodes = nodes }

    deinit {
        let root = root.load(ordering: .relaxed)
        if root != 0 { free(root, level: Int(height.load(ordering: .relaxed)) - 1) }
    }

    // Relaxed, here and below: the object's lock orders every access.
    private var top: (node: UInt64, height: Int) {
        (root.load(ordering: .relaxed), Int(height.load(ordering: .relaxed)))
    }

    private func setTop(_ node: UInt64, _ levels: Int) {
        root.store(node, ordering: .relaxed)
        height.store(UInt64(levels), ordering: .relaxed)
    }

    private func word(_ node: UInt64, _ index: Int) -> UnsafeMutablePointer<UInt64> {
        precondition(node != 0 && index >= 0 && index < PageNode.slots)
        // Sound: a node is that many bytes, which `nodes` gave and has not got back.
        return unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(node) + 8 * UInt(index))!
    }

    private func load(_ node: UInt64, _ index: Int) -> UInt64 {
        // Sound: a word of a node of this tree, which the object's lock guards.
        unsafe word(node, index).pointee
    }

    private func store(_ node: UInt64, _ index: Int, _ value: UInt64) {
        // Sound: as in `load`.
        unsafe word(node, index).pointee = value
    }

    private static func digit(_ page: UInt64, _ level: Int) -> Int {
        Int(truncatingIfNeeded: page >> UInt64(PageNode.bits * level)) & (PageNode.slots - 1)
    }

    /// Whether a tree of this height reaches the page.
    private static func reaches(_ levels: Int, _ page: UInt64) -> Bool {
        levels > 0 && (levels >= PageNode.levels || page >> UInt64(PageNode.bits * levels) == 0)
    }

    /// The node of the lowest level that holds the page's slot, or 0.
    private func leaf(_ page: UInt64) -> UInt64 {
        var (node, levels) = top
        if !Self.reaches(levels, page) { return 0 }
        var level = levels - 1
        while level > 0 && node != 0 {
            node = load(node, Self.digit(page, level))
            level -= 1
        }
        return node
    }

    public borrowing func slot(_ page: UInt64) -> PageSlot {
        let node = leaf(page)
        return node == 0 ? .empty : PageSlot(rawValue: load(node, Self.digit(page, 0)))
    }

    public borrowing func set(_ page: UInt64, _ slot: PageSlot) {
        let node = leaf(page)
        guard node != 0 else { panic("page \(page) has no place in its object") }
        store(node, Self.digit(page, 0), slot.rawValue)
    }

    public borrowing func makePlace(_ page: UInt64) throws(Errno) {
        precondition(page < PageNode.pageLimit, "a page beyond every object")
        if leaf(page) != 0 { return }
        var (node, levels) = top
        var needed = 1
        while !Self.reaches(needed, page) { needed += 1 }
        let height = max(needed, levels)

        // All nodes are taken before anything is changed: new ones above the root, and the
        // missing ones on the way to the page.
        var missing: Int
        if node == 0 {
            missing = height
        } else if height == levels {
            var at = node
            var level = levels - 1
            while level > 0 {
                at = load(at, Self.digit(page, level))
                if at == 0 { break }
                level -= 1
            }
            // `at` is missing at `level - 1`, and so are all below it.
            missing = level
        } else {
            // The way to the page leaves the old tree at the new root.
            missing = (height - levels) + (height - 1)
        }

        var stock = InlineArray<18, UInt64>(repeating: 0)
        for index in 0..<missing {
            stock[index] = nodes.take()
            if stock[index] == 0 {
                for given in 0..<index { nodes.give(stock[given]) }
                throw .ENOMEM
            }
        }
        func fresh() -> UInt64 {
            missing -= 1
            let new = stock[missing]
            for index in 0..<PageNode.slots { store(new, index, 0) }
            return new
        }

        if node == 0 {
            node = fresh()
            levels = height
        }
        while levels < height {
            let above = fresh()
            store(above, 0, node)
            node = above
            levels += 1
        }
        setTop(node, levels)
        var level = levels - 1
        while level > 0 {
            var below = load(node, Self.digit(page, level))
            if below == 0 {
                below = fresh()
                store(node, Self.digit(page, level), below)
            }
            node = below
            level -= 1
        }
        precondition(missing == 0, "the nodes of a place were miscounted")
    }

    public borrowing func next(_ page: UInt64, before end: UInt64) -> UInt64? {
        let (root, levels) = top
        var page = page
        let end = min(end, PageNode.pageLimit)
        // Each round either finds the page, or moves past a subtree that has nothing.
        search: while page < end && Self.reaches(levels, page) {
            var node = root
            var level = levels - 1
            while true {
                let shift = UInt64(PageNode.bits * level)
                var index = Self.digit(page, level)
                let first = index
                while index < PageNode.slots && load(node, index) == 0 { index += 1 }
                if index == PageNode.slots {
                    // Past all that this node covers.
                    let above = shift + UInt64(PageNode.bits)
                    page = ((page >> above) + 1) << above
                    continue search
                }
                if index != first { page = ((page >> shift) + UInt64(index - first)) << shift }
                if level == 0 { return page < end ? page : nil }
                if page >= end { return nil }
                node = load(node, index)
                level -= 1
            }
        }
        return nil
    }

    public static var together: UInt64 { UInt64(PageNode.slots) }

    public borrowing func trim(_ pages: Range<UInt64>) {
        var (node, levels) = top
        if node == 0 || pages.isEmpty { return }
        if prune(node, level: levels - 1, first: 0, pages) {
            nodes.give(node)
            return setTop(0, 0)
        }
        // A root with nothing but its first branch is not needed.
        while levels > 1 {
            var index = 1
            while index < PageNode.slots && load(node, index) == 0 { index += 1 }
            let below = load(node, 0)
            if index < PageNode.slots || below == 0 { break }
            nodes.give(node)
            node = below
            levels -= 1
        }
        setTop(node, levels)
    }

    /// Gives back the empty nodes below `node`, which covers some of `pages`, that do so too.
    /// True when `node` is empty itself. It calls itself once for each level, of which there
    /// are 9.
    private func prune(_ node: UInt64, level: Int, first: UInt64, _ pages: Range<UInt64>) -> Bool {
        let span = UInt64(1) << UInt64(PageNode.bits * level)
        var isEmpty = true
        for index in 0..<PageNode.slots {
            let child = load(node, index)
            if child == 0 { continue }
            let start = first &+ UInt64(index) &* span
            if level > 0 && start < pages.upperBound && start &+ (span - 1) >= pages.lowerBound
                && prune(child, level: level - 1, first: start, pages) {
                nodes.give(child)
                store(node, index, 0)
            } else {
                isEmpty = false
            }
        }
        return isEmpty
    }

    /// The whole subtree. As `prune`, at most 9 deep.
    private func free(_ node: UInt64, level: Int) {
        if level > 0 {
            for index in 0..<PageNode.slots {
                let child = load(node, index)
                if child != 0 { free(child, level: level - 1) }
            }
        }
        nodes.give(node)
    }
}
