// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Where there is room. The largest gap below each node leaves out every subtree that has no
// gap large enough, so with no alignment this is one walk down. With one, a gap that is
// large enough may hold no aligned run of pages, and the walk goes on to the next.

extension EntryMap where Entry: ~Copyable {
    /// The lowest page at or above `hint` where `pages` pages are free, that is a multiple of
    /// `alignment`, a power of two, and after which they end at or below `limit` and inside
    /// the map. Nil when there is none.
    public borrowing func lowestGap(
        pages: UInt64, atOrAbove hint: UInt64 = 0, alignment: UInt64 = 1, below limit: UInt64 = .max
    ) -> UInt64? {
        requireWanted(pages, alignment)
        let from = max(hint, bounds.first)
        let top = min(limit, bounds.end)
        // The first aligned page of `start..<end` with room behind it.
        func fit(_ start: UInt64, _ end: UInt64) -> UInt64? {
            let (up, overflow) = max(start, from).addingReportingOverflow(alignment - 1)
            let page = up & ~(alignment - 1)
            let end = min(end, top)
            return !overflow && page < end && end - page >= pages ? page : nil
        }
        if !root.exists { return fit(bounds.first, bounds.end) }
        if let page = fit(bounds.first, root.node.lowest) { return page }
        var link = root
        var step = Step.enter
        while link.exists {
            switch step {
            case .enter:
                // Nothing in it, or all of it below what is asked, or above.
                if link.node.gap < pages || link.node.highest <= from || link.node.lowest >= top {
                    step = .leave
                } else if link.node.left.exists {
                    link = link.node.left
                } else {
                    step = .between
                }
            case .between:
                let left = link.node.left, right = link.node.right
                if left.exists, let page = fit(left.node.highest, link.node.first) { return page }
                if right.exists {
                    if let page = fit(link.node.end, right.node.lowest) { return page }
                    link = right
                    step = .enter
                } else {
                    step = .leave
                }
            case .leave:
                let parent = link.node.parent
                if parent.exists { step = parent.node.left == link ? .between : .leave }
                link = parent
            }
        }
        return fit(root.node.highest, bounds.end)
    }

    /// The highest such page: the pages end at or below `limit`.
    public borrowing func highestGap(pages: UInt64, below limit: UInt64 = .max, alignment: UInt64 = 1) -> UInt64? {
        requireWanted(pages, alignment)
        let top = min(limit, bounds.end)
        // The last aligned page of `start..<end` with room behind it.
        func fit(_ start: UInt64, _ end: UInt64) -> UInt64? {
            let end = min(end, top)
            if end <= start || end - start < pages { return nil }
            let page = (end - pages) & ~(alignment - 1)
            return page >= start ? page : nil
        }
        if !root.exists { return fit(bounds.first, bounds.end) }
        if let page = fit(root.node.highest, bounds.end) { return page }
        var link = root
        var step = Step.enter
        while link.exists {
            switch step {
            case .enter:
                if link.node.gap < pages || link.node.lowest >= top {
                    step = .leave
                } else if link.node.right.exists {
                    link = link.node.right
                } else {
                    step = .between
                }
            case .between:
                let left = link.node.left, right = link.node.right
                if right.exists, let page = fit(link.node.end, right.node.lowest) { return page }
                if left.exists {
                    if let page = fit(left.node.highest, link.node.first) { return page }
                    link = left
                    step = .enter
                } else {
                    step = .leave
                }
            case .leave:
                let parent = link.node.parent
                if parent.exists { step = parent.node.right == link ? .between : .leave }
                link = parent
            }
        }
        return fit(bounds.first, root.node.lowest)
    }

    private func requireWanted(_ pages: UInt64, _ alignment: UInt64) {
        guard pages > 0, alignment > 0, alignment & (alignment - 1) == 0 else {
            panic("entry map: room for \(pages) pages aligned to \(alignment)")
        }
    }
}

/// Where a walk of the tree is at a node: coming to it, between its two sides, or done.
private enum Step { case enter, between, leave }
