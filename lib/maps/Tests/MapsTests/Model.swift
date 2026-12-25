// SPDX-License-Identifier: BSD-2-Clause
@testable import Maps

/// The map as a plain array of pages, which is slow and plainly right.
struct Model {
    struct Page: Equatable {
        var kind: UInt8
        var offset: UInt64
        var value: UInt8
        /// Whether an entry begins here.
        var starts: Bool
    }

    let base: UInt64
    var pages: [Page?]

    init(base: UInt64, count: Int) {
        self.base = base
        pages = Array(repeating: nil, count: count)
    }

    var end: UInt64 { base + UInt64(pages.count) }

    subscript(page: UInt64) -> Page? {
        get { page < base || page >= end ? nil : pages[Int(page - base)] }
        set { pages[Int(page - base)] = newValue }
    }

    var entries: Int { pages.reduce(0) { $0 + ($1?.starts == true ? 1 : 0) } }

    func isFree(_ range: PageSpan) -> Bool { (range.first..<range.end).allSatisfy { self[$0] == nil } }

    mutating func insert(_ range: PageSpan, kind: UInt8, offset: UInt64, value: UInt8) {
        for page in range.first..<range.end {
            self[page] = Page(kind: kind, offset: offset &+ (page - range.first), value: value, starts: page == range.first)
        }
        join(range)
    }

    mutating func split(at page: UInt64) {
        if self[page] != nil { self[page]!.starts = true }
    }

    /// Returns what was taken out, as the pieces of entries.
    mutating func cut(_ range: PageSpan) -> [(PageSpan, Page)] {
        split(at: range.first)
        split(at: range.end)
        let removed = entries(in: range)
        for page in range.first..<range.end { self[page] = nil }
        return removed
    }

    mutating func change(_ range: PageSpan, to value: UInt8) {
        split(at: range.first)
        split(at: range.end)
        for page in range.first..<range.end where self[page] != nil { self[page]!.value = value }
        join(range)
    }

    mutating func join(_ range: PageSpan) {
        var page = max(range.first, base + 1)
        while page <= range.end, page < end {
            if let before = self[page - 1], let here = self[page], here.starts, before.kind != Piece.alone,
               before.kind == here.kind, before.value == here.value, here.offset == before.offset &+ 1 {
                self[page]!.starts = false
            }
            page += 1
        }
    }

    /// The entries with a page in `range`, each with all its pages and its first page's words.
    func entries(in range: PageSpan) -> [(PageSpan, Page)] {
        var found: [(PageSpan, Page)] = []
        var page = base
        while page < end {
            guard let head = self[page] else { page += 1; continue }
            var next = page + 1
            while let other = self[next], !other.starts { next += 1 }
            let span = PageSpan(first: page, end: next)
            if span.intersection(range) != nil { found.append((span, head)) }
            page = next
        }
        return found
    }

    /// The lowest page that the search may give, the slow way.
    func lowestGap(pages wanted: UInt64, from: UInt64, alignment: UInt64, limit: UInt64) -> UInt64? {
        var page = max(from, base)
        let top = min(limit, end)
        while page < top, top - page >= wanted {
            if page & (alignment - 1) == 0, isFree(PageSpan(first: page, count: wanted)) { return page }
            page += 1
        }
        return nil
    }

    func highestGap(pages wanted: UInt64, alignment: UInt64, limit: UInt64) -> UInt64? {
        let top = min(limit, end)
        if top < base || top - base < wanted { return nil }
        var page = top - wanted
        while true {
            if page & (alignment - 1) == 0, isFree(PageSpan(first: page, count: wanted)) { return page }
            if page == base { return nil }
            page -= 1
        }
    }
}
