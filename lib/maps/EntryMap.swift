// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What the entry of a map must be able to do. The map knows an entry's pages, and the
/// entry does not: what it says of its own place, such as an offset into an object, is that
/// of its first page.
public protocol MapEntry: ~Copyable {
    /// `pages` pages stay with this entry. Returns the entry for those behind them. Cannot
    /// fail, so it takes no memory.
    mutating func split(after pages: UInt64) -> Self
    /// Whether `next`, which begins where this one's `pages` pages end, is equal in all
    /// fields and continues it: the two can then be one entry, which is this one.
    borrowing func continues(into next: borrowing Self, after pages: UInt64) -> Bool
}

/// Entries at ranges of pages that do not overlap, in order, within the pages that the map
/// covers. An AVL tree by address, in which each node knows the largest gap below it.
///
/// A look-up writes nothing, so many may go on at once under a shared lock. A change needs
/// the map exclusively, takes the spare nodes that it may need before it changes anything,
/// and then cannot fail. No function calls itself.
public struct EntryMap<Entry: MapEntry & ~Copyable>: ~Copyable {
    /// The pages that the map covers.
    public let bounds: PageSpan
    var root = Link<Entry>.none
    /// The number of entries.
    public private(set) var count = 0

    public init(covering bounds: PageSpan) { self.bounds = bounds }
    public init(first: UInt64, end: UInt64) { bounds = PageSpan(first: first, end: end) }

    public var isEmpty: Bool { count == 0 }

    // MARK: Looking

    /// Lends the entry that holds `page`, with all its pages. Nil when none does.
    public borrowing func withEntry<R: ~Copyable, E: Error>(
        at page: UInt64, _ body: (PageSpan, borrowing Entry) throws(E) -> R
    ) throws(E) -> R? {
        let link = find(atOrAfter: page)
        if !link.exists || link.node.first > page { return nil }
        return try body(PageSpan(first: link.node.first, end: link.node.end), link.node.entry!)
    }

    /// Lends the entry that holds `page`, or else the next one after it. Nil when there is none.
    public borrowing func withEntry<R: ~Copyable, E: Error>(
        atOrAfter page: UInt64, _ body: (PageSpan, borrowing Entry) throws(E) -> R
    ) throws(E) -> R? {
        let link = find(atOrAfter: page)
        if !link.exists { return nil }
        return try body(PageSpan(first: link.node.first, end: link.node.end), link.node.entry!)
    }

    /// As `withEntry(at:)`, and the entry may be changed. Its pages may not. Nothing is
    /// joined: call `join` after a change that could make neighbours equal.
    public mutating func updateEntry<R: ~Copyable, E: Error>(
        at page: UInt64, _ body: (PageSpan, inout Entry) throws(E) -> R
    ) throws(E) -> R? {
        let link = find(atOrAfter: page)
        if !link.exists || link.node.first > page { return nil }
        return try body(PageSpan(first: link.node.first, end: link.node.end), &link.node.entry!)
    }

    public mutating func updateEntry<R: ~Copyable, E: Error>(
        atOrAfter page: UInt64, _ body: (PageSpan, inout Entry) throws(E) -> R
    ) throws(E) -> R? {
        let link = find(atOrAfter: page)
        if !link.exists { return nil }
        return try body(PageSpan(first: link.node.first, end: link.node.end), &link.node.entry!)
    }

    /// All entries, by address.
    public borrowing func forEach<E: Error>(_ body: (PageSpan, borrowing Entry) throws(E) -> Void) throws(E) {
        try forEach(in: bounds, body)
    }

    /// The entries that have a page in `range`, by address, each with all its pages.
    public borrowing func forEach<E: Error>(
        in range: PageSpan, _ body: (PageSpan, borrowing Entry) throws(E) -> Void
    ) throws(E) {
        var link = find(atOrAfter: range.first)
        while link.exists, link.node.first < range.end {
            try body(PageSpan(first: link.node.first, end: link.node.end), link.node.entry!)
            link = Self.successor(link)
        }
    }

    // MARK: Changing

    /// Puts an entry at pages that are free, and joins it with what continues it on either
    /// side. Needs one spare. Panics when a page of `range` is taken or outside the map.
    public mutating func insert(
        _ entry: consuming Entry, at range: PageSpan, _ spares: inout SpareNodes<Entry>,
        joined: inout JoinedEntries<Entry>
    ) {
        requireInside(range)
        spares.require(1)
        let next = find(atOrAfter: range.first)
        if next.exists, next.node.first < range.end {
            panic("""
                entry map: \(hex: range.first)..<\(hex: range.end) overlaps \
                \(hex: next.node.first)..<\(hex: next.node.end)
                """)
        }
        let link = spares.take()
        link.node.first = range.first
        link.node.end = range.end
        link.node.entry = consume entry
        attach(link)
        join(range, into: &joined)
    }

    /// Puts the first of `removed` back, at `range`, with its entry as `change` leaves it.
    /// The entry stays in its node: nothing is allocated, and a large one is not copied to
    /// the stack. False when `removed` is empty.
    @discardableResult
    public mutating func insert(
        _ removed: inout RemovedEntries<Entry>, at range: PageSpan, joined: inout JoinedEntries<Entry>,
        _ change: (inout Entry) -> Void
    ) -> Bool {
        requireInside(range)
        let next = find(atOrAfter: range.first)
        if next.exists, next.node.first < range.end {
            panic("""
                entry map: \(hex: range.first)..<\(hex: range.end) overlaps \
                \(hex: next.node.first)..<\(hex: next.node.end)
                """)
        }
        guard let link = removed.list.popFirst() else { return false }
        link.node.first = range.first
        link.node.end = range.end
        change(&link.node.entry!)
        attach(link)
        join(range, into: &joined)
        return true
    }

    /// Splits the entry that holds `page` and the page before it, so that an entry begins at
    /// `page`. Does nothing when none does. Needs one spare.
    public mutating func split(at page: UInt64, _ spares: inout SpareNodes<Entry>) {
        spares.require(1)
        splitEntry(at: page, &spares)
    }

    /// Takes all pages of `range` out of the map. The entries that had them go to `removed`,
    /// by address. One that reaches beyond `range` is split, and what is outside stays.
    /// Needs two spares.
    public mutating func cut(_ range: PageSpan, _ spares: inout SpareNodes<Entry>, into removed: inout RemovedEntries<Entry>) {
        requireInside(range)
        spares.require(2)
        splitEntry(at: range.first, &spares)
        splitEntry(at: range.end, &spares)
        var link = find(atOrAfter: range.first)
        while link.exists, link.node.first < range.end {
            // Unlinking moves links, not entries, so the next node stays where it is.
            let next = Self.successor(link)
            unlink(link)
            removed.list.append(link)
            link = next
        }
    }

    /// Takes the whole entry that holds `page` out, to `removed`. It splits nothing, so it
    /// needs no spare, and cannot fail: for whoever must not need memory to remove. False
    /// when no entry holds the page.
    @discardableResult
    public mutating func remove(at page: UInt64, into removed: inout RemovedEntries<Entry>) -> Bool {
        let link = find(atOrAfter: page)
        if !link.exists || link.node.first > page { return false }
        unlink(link)
        removed.list.append(link)
        return true
    }

    /// Lends each entry's part within `range` to `body`, by address. Entries that reach
    /// beyond it are split first, and afterwards neighbours that are equal are joined. Gaps
    /// are passed over. `body` cannot throw: whatever may refuse the change is asked before,
    /// with `forEach(in:)`. Needs two spares.
    public mutating func changeEntries(
        in range: PageSpan, _ spares: inout SpareNodes<Entry>, joined: inout JoinedEntries<Entry>,
        _ body: (PageSpan, inout Entry) -> Void
    ) {
        requireInside(range)
        spares.require(2)
        splitEntry(at: range.first, &spares)
        splitEntry(at: range.end, &spares)
        var link = find(atOrAfter: range.first)
        while link.exists, link.node.first < range.end {
            body(PageSpan(first: link.node.first, end: link.node.end), &link.node.entry!)
            link = Self.successor(link)
        }
        join(range, into: &joined)
    }

    /// Joins the neighbours that are equal and continue each other, where either of them has
    /// a page in `range` or touches it.
    public mutating func join(_ range: PageSpan, into joined: inout JoinedEntries<Entry>) {
        var link = find(atOrAfter: range.first == 0 ? 0 : range.first - 1)
        while link.exists {
            let next = Self.successor(link)
            if !next.exists || next.node.first > range.end { break }
            if link.node.end == next.node.first,
               link.node.entry!.continues(into: next.node.entry!, after: link.node.end - link.node.first) {
                let end = next.node.end
                unlink(next)
                joined.list.append(next)
                link.node.end = end
                rebalance(from: link)
            } else {
                link = next
            }
        }
    }

    // MARK: The tree

    private func requireInside(_ range: PageSpan) {
        guard range.first >= bounds.first, range.end <= bounds.end else {
            panic("""
                entry map: \(hex: range.first)..<\(hex: range.end) is outside \
                \(hex: bounds.first)..<\(hex: bounds.end)
                """)
        }
    }

    /// The lowest node that ends after `page`.
    private borrowing func find(atOrAfter page: UInt64) -> Link<Entry> {
        var link = root
        var best = Link<Entry>.none
        while link.exists {
            if link.node.end > page {
                best = link
                link = link.node.left
            } else {
                link = link.node.right
            }
        }
        return best
    }

    static func successor(_ of: Link<Entry>) -> Link<Entry> {
        var link = of.node.right
        if link.exists {
            while link.node.left.exists { link = link.node.left }
            return link
        }
        link = of
        var parent = link.node.parent
        while parent.exists, parent.node.right == link {
            link = parent
            parent = link.node.parent
        }
        return parent
    }

    private mutating func splitEntry(at page: UInt64, _ spares: inout SpareNodes<Entry>) {
        let link = find(atOrAfter: page)
        if !link.exists || link.node.first >= page { return }
        let back = spares.take()
        back.node.first = page
        back.node.end = link.node.end
        let entry = link.node.entry!.split(after: page - link.node.first)
        back.node.entry = consume entry
        link.node.end = page
        // It goes below `link`, so the walk up from it brings `link` up to date too.
        attach(back)
    }

    /// Puts a node with its pages and entry into the tree.
    private mutating func attach(_ link: Link<Entry>) {
        var parent = Link<Entry>.none
        var below = root
        while below.exists {
            parent = below
            below = link.node.first < below.node.first ? below.node.left : below.node.right
        }
        link.node.parent = parent
        if !parent.exists {
            root = link
        } else if link.node.first < parent.node.first {
            parent.node.left = link
        } else {
            parent.node.right = link
        }
        count += 1
        rebalance(from: link)
    }

    /// Takes a node out of the tree. The caller owns it afterwards.
    private mutating func unlink(_ link: Link<Entry>) {
        let left = link.node.left, right = link.node.right
        var changed: Link<Entry>
        if !left.exists || !right.exists {
            changed = link.node.parent
            replace(link, with: left.exists ? left : right)
        } else {
            // The next node takes its place.
            var next = right
            while next.node.left.exists { next = next.node.left }
            if next == right {
                changed = next
            } else {
                changed = next.node.parent
                replace(next, with: next.node.right)
                next.node.right = right
                right.node.parent = next
            }
            next.node.left = left
            left.node.parent = next
            replace(link, with: next)
        }
        count -= 1
        rebalance(from: changed)
    }

    /// Puts `new`, or nothing, where `old` hangs.
    private mutating func replace(_ old: Link<Entry>, with new: Link<Entry>) {
        let parent = old.node.parent
        if !parent.exists {
            root = new
        } else if parent.node.left == old {
            parent.node.left = new
        } else {
            parent.node.right = new
        }
        if new.exists { new.node.parent = parent }
    }

    private static func height(_ link: Link<Entry>) -> Int { link.exists ? Int(link.node.height) : 0 }

    /// What a node knows of its subtree, from its children.
    private static func update(_ link: Link<Entry>) {
        let left = link.node.left, right = link.node.right
        var lowest = link.node.first, highest = link.node.end, gap: UInt64 = 0
        if left.exists {
            lowest = left.node.lowest
            gap = max(left.node.gap, link.node.first - left.node.highest)
        }
        if right.exists {
            highest = right.node.highest
            gap = max(gap, max(right.node.gap, right.node.lowest - link.node.end))
        }
        link.node.lowest = lowest
        link.node.highest = highest
        link.node.gap = gap
        link.node.height = UInt8(truncatingIfNeeded: 1 + max(height(left), height(right)))
    }

    /// The right child takes the node's place. Returns it.
    private mutating func rotateLeft(_ link: Link<Entry>) -> Link<Entry> {
        let up = link.node.right
        let between = up.node.left
        link.node.right = between
        if between.exists { between.node.parent = link }
        replace(link, with: up)
        up.node.left = link
        link.node.parent = up
        Self.update(link)
        Self.update(up)
        return up
    }

    private mutating func rotateRight(_ link: Link<Entry>) -> Link<Entry> {
        let up = link.node.left
        let between = up.node.right
        link.node.left = between
        if between.exists { between.node.parent = link }
        replace(link, with: up)
        up.node.right = link
        link.node.parent = up
        Self.update(link)
        Self.update(up)
        return up
    }

    /// From a node that changed up to the root: brings each up to date, and in balance. All
    /// the way, since pages and gaps can change where heights do not.
    private mutating func rebalance(from start: Link<Entry>) {
        var link = start
        while link.exists {
            Self.update(link)
            let left = link.node.left, right = link.node.right
            let balance = Self.height(left) - Self.height(right)
            if balance > 1 {
                if Self.height(left.node.left) < Self.height(left.node.right) { _ = rotateLeft(left) }
                link = rotateRight(link)
            } else if balance < -1 {
                if Self.height(right.node.right) < Self.height(right.node.left) { _ = rotateRight(right) }
                link = rotateLeft(link)
            }
            link = link.node.parent
        }
    }

    // MARK: The end, and tests

    deinit {
        // From the leaves up, with no calls into each other.
        var link = root
        while link.exists {
            if link.node.left.exists {
                link = link.node.left
            } else if link.node.right.exists {
                link = link.node.right
            } else {
                let parent = link.node.parent
                if parent.exists {
                    if parent.node.left == link { parent.node.left = .none } else { parent.node.right = .none }
                }
                link.free()
                link = parent
            }
        }
    }

    /// For tests: whether the tree is what it should be. Order, balance, heights, gaps,
    /// parents and the count.
    borrowing func isSound() -> Bool {
        if root.exists, root.node.parent.exists { return false }
        var link = root
        if link.exists {
            while link.node.left.exists { link = link.node.left }
        }
        var number = 0
        var end = bounds.first
        while link.exists {
            let left = link.node.left, right = link.node.right
            if link.node.first < end || link.node.first >= link.node.end || link.node.end > bounds.end { return false }
            if left.exists, left.node.parent != link || left.node.highest > link.node.first { return false }
            if right.exists, right.node.parent != link || right.node.lowest < link.node.end { return false }
            if abs(Self.height(left) - Self.height(right)) > 1 { return false }
            if Int(link.node.height) != 1 + max(Self.height(left), Self.height(right)) { return false }
            var lowest = link.node.first, highest = link.node.end, gap: UInt64 = 0
            if left.exists {
                lowest = left.node.lowest
                gap = max(left.node.gap, link.node.first &- left.node.highest)
            }
            if right.exists {
                highest = right.node.highest
                gap = max(gap, max(right.node.gap, right.node.lowest &- link.node.end))
            }
            if link.node.lowest != lowest || link.node.highest != highest || link.node.gap != gap { return false }
            end = link.node.end
            number += 1
            link = Self.successor(link)
        }
        return number == count
    }
}

// The lock around a map keeps its changes apart, and a look-up writes nothing.
extension EntryMap: @unchecked Sendable where Entry: Sendable & ~Copyable {}
