// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KernelFoundation
import Testing
@testable import Maps

private func span(_ first: UInt64, _ end: UInt64) -> PageSpan { PageSpan(first: first, end: end) }

/// The map, seen through its look-ups only, which take it borrowed.
private func contents(_ map: borrowing EntryMap<Piece>) -> [(PageSpan, Model.Page)] {
    var found: [(PageSpan, Model.Page)] = []
    map.forEach { pages, piece in
        found.append((pages, Model.Page(kind: piece.kind, offset: piece.offset, value: piece.value, starts: true)))
    }
    return found
}

private func same(_ one: [(PageSpan, Model.Page)], _ other: [(PageSpan, Model.Page)]) -> Bool {
    one.count == other.count && zip(one, other).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
}

private func compare(_ map: borrowing EntryMap<Piece>, _ model: Model, _ random: inout Random, _ step: Int) {
    let sound = map.isSound()
    #expect(sound, "step \(step)")
    let whole = span(model.base, model.end)
    #expect(same(contents(map), model.entries(in: whole)), "step \(step)")
    let count = map.count
    #expect(count == model.entries, "step \(step)")
    let isEmpty = map.isEmpty
    #expect(isEmpty == (model.entries == 0))

    // Look-ups and walks of a part.
    for _ in 0..<4 {
        let page = model.base + UInt64.random(in: 0..<UInt64(model.pages.count), using: &random)
        let range = span(page, page + min(model.end - page, UInt64.random(in: 1...20, using: &random)))
        var walked: [PageSpan] = []
        map.forEach(in: range) { pages, _ in walked.append(pages) }
        #expect(walked == model.entries(in: range).map(\.0), "step \(step)")

        let held = model.entries(in: span(page, page + 1)).first
        let at = map.withEntry(at: page) { pages, piece in (pages, piece.value) }
        #expect(at?.0 == held?.0 && at?.1 == held?.1.value, "step \(step)")
        let after = map.withEntry(atOrAfter: page) { pages, _ in pages }
        #expect(after == model.entries(in: span(page, model.end)).first?.0, "step \(step)")
    }

    // The searches for room.
    for _ in 0..<6 {
        let wanted = UInt64.random(in: 1...(Bool.random(using: &random) ? 4 : 40), using: &random)
        let alignment: UInt64 = 1 << UInt64.random(in: 0...(Bool.random(using: &random) ? 0 : 6), using: &random)
        func somewhere() -> UInt64 {
            let low = model.base > 20 ? model.base - 20 : 0
            let high = model.end < .max - 20 ? model.end + 20 : .max
            return UInt64.random(in: low...high, using: &random)
        }
        let hint = Int.random(in: 0..<4, using: &random) == 0 ? 0 : somewhere()
        let limit = Int.random(in: 0..<4, using: &random) == 0 ? .max : somewhere()
        let lowest = map.lowestGap(pages: wanted, atOrAbove: hint, alignment: alignment, below: limit)
        #expect(lowest == model.lowestGap(pages: wanted, from: hint, alignment: alignment, limit: limit),
                "step \(step): \(wanted) pages, from \(hint), aligned \(alignment), below \(limit)")
        let highest = map.highestGap(pages: wanted, below: limit, alignment: alignment)
        #expect(highest == model.highestGap(pages: wanted, alignment: alignment, limit: limit),
                "step \(step): \(wanted) pages, aligned \(alignment), below \(limit)")
    }
}

private func makeSpares(_ count: Int) throws -> SpareNodes<Piece> {
    try SpareNodes(count)
}

/// Random changes of a map and of the model, compared after each. Some are refused memory.
private func run(seed: UInt64, base: UInt64, size: Int, steps: Int) throws {
    var random = Random(seed)
    let tally = Tally()
    let before = Heap.live
    var refused = 0
    do {
        var map = EntryMap<Piece>(first: base, end: base + UInt64(size))
        var model = Model(base: base, count: size)
        var removed = RemovedEntries<Piece>()
        var expected: [(PageSpan, Model.Page)] = []
        var joined = JoinedEntries<Piece>()

        for step in 0..<steps {
            let first = base + UInt64.random(in: 0..<UInt64(size), using: &random)
            let longest = Int.random(in: 0..<10, using: &random) == 0 ? UInt64(size) : 12
            let range = span(first, first + min(base + UInt64(size) - first, UInt64.random(in: 1...longest, using: &random)))
            let operation = Int.random(in: 0..<20, using: &random)
            let kind = UInt8.random(in: 0...3, using: &random) == 3 ? Piece.alone : UInt8.random(in: 0...1, using: &random)
            let value = UInt8.random(in: 0...1, using: &random)
            let need = [1, 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 1, 1, 0, 0, 3][operation]
            // Exactly what is needed, so that a change that takes more is seen, or all three.
            let asked = Bool.random(using: &random) ? need : 3

            // Each of the allocations fails in turn.
            if asked > 0, Int.random(in: 0..<8, using: &random) == 0 {
                Heap.left = Int.random(in: 0..<asked, using: &random)
                let live = Heap.live, pieces = tally.live
                #expect(throws: Errno.ENOMEM) { _ = try makeSpares(asked) }
                Heap.left = -1
                #expect(Heap.live == live && tally.live == pieces, "step \(step)")
                refused += 1
                compare(map, model, &random, step)
                continue
            }
            var spares = try makeSpares(asked)
            // No change asks for memory once it has begun.
            Heap.left = 0
            switch operation {
            case 0..<8:
                if model.isFree(range) {
                    // Offsets that follow the address join, and now and then one that does not.
                    let offset = first &+ (Int.random(in: 0..<8, using: &random) == 0 ? 7 : 0)
                    map.insert(Piece(kind: kind, offset: offset, value: value, tally), at: range, &spares, joined: &joined)
                    model.insert(range, kind: kind, offset: offset, value: value)
                }
            case 8..<12:
                map.cut(range, &spares, into: &removed)
                expected += model.cut(range)
            case 12..<15:
                map.changeEntries(in: range, &spares, joined: &joined) { pages, piece in
                    #expect(pages.intersection(range) == pages)
                    piece.value = value
                }
                model.change(range, to: value)
            case 15..<17:
                map.split(at: first, &spares)
                model.split(at: first)
            case 17:
                map.join(range, into: &joined)
                model.join(range)
            case 18:
                // A change through a look-up joins nothing by itself.
                let held = model.entries(in: span(first, base + UInt64(size))).first
                let changed: ()? = map.updateEntry(atOrAfter: first) { pages, piece in
                    #expect(pages == held?.0)
                    piece.value = value
                }
                #expect((changed != nil) == (held != nil))
                if let held {
                    for page in held.0.first..<held.0.end { model[page]!.value = value }
                }
            default:
                // As `mmap` over what is there: one set of spares for both.
                map.cut(range, &spares, into: &removed)
                expected += model.cut(range)
                map.insert(Piece(kind: kind, offset: first, value: value, tally), at: range, &spares, joined: &joined)
                model.insert(range, kind: kind, offset: first, value: value)
            }
            Heap.left = -1
            _ = consume spares

            // The list has what was cut, in order.
            var listed: [(PageSpan, Model.Page)] = []
            removed.forEach { pages, piece in
                listed.append((pages, Model.Page(kind: piece.kind, offset: piece.offset, value: piece.value, starts: true)))
            }
            #expect(same(listed, expected), "step \(step)")
            #expect(removed.count == expected.count)
            compare(map, model, &random, step)

            // Every entry is in the map or in one of the lists, and so is its node.
            let held = map.count + removed.count + joined.count
            #expect(tally.live == held, "step \(step)")
            #expect(Heap.live == before + held, "step \(step)")

            // The lists are emptied now and then, one at a time.
            while Int.random(in: 0..<3, using: &random) != 0, let taken = removed.popFirst() {
                let (pages, piece) = expected.removeFirst()
                #expect(taken.pages == pages && taken.entry.offset == piece.offset)
            }
            while Int.random(in: 0..<3, using: &random) != 0, joined.popFirst() != nil {}
        }
        // The map and the lists end here with what is left in them.
    }
    #expect(tally.live == 0)
    #expect(Heap.live == before)
    #expect(refused > steps / 40)
}

@Suite(.serialized) struct EntryMapTests {
    @Test(arguments: 0..<12) func againstAnArray(seed: Int) throws {
        try run(seed: UInt64(seed), base: seed % 3 == 0 ? 0 : 1000, size: seed % 2 == 0 ? 64 : 300, steps: 1500)
    }

    /// The last pages of a 57-bit address space, and of the numbers there are.
    @Test(arguments: [(1 << 45) - 300, UInt64.max - 300]) func atTheTop(base: UInt64) throws {
        for seed in 0..<3 {
            try run(seed: UInt64(seed) + 100, base: base, size: 300, steps: 800)
        }
    }

    @Test func aWholeAddressSpace() throws {
        let tally = Tally()
        let top: UInt64 = 1 << 45
        var map = EntryMap<Piece>(first: 0, end: top)
        var joined = JoinedEntries<Piece>()
        var spares = try makeSpares(1)
        #expect(map.lowestGap(pages: top) == 0 && map.highestGap(pages: top) == 0)
        #expect(map.lowestGap(pages: top + 1) == nil && map.highestGap(pages: .max) == nil)
        map.insert(Piece(tally), at: span(0, 10), &spares, joined: &joined)
        spares = try makeSpares(1)
        map.insert(Piece(tally), at: span(top - 10, top), &spares, joined: &joined)
        #expect(map.isSound() == true)
        #expect(map.lowestGap(pages: top - 20) == 10 && map.highestGap(pages: top - 20) == 10)
        #expect(map.lowestGap(pages: top - 19) == nil && map.highestGap(pages: top - 19) == nil)
        #expect(map.lowestGap(pages: 1, atOrAbove: top - 11) == top - 11)
        #expect(map.lowestGap(pages: 2, atOrAbove: top - 11) == nil)
        #expect(map.lowestGap(pages: 1, atOrAbove: .max) == nil)
        #expect(map.highestGap(pages: 1) == top - 11)
        #expect(map.lowestGap(pages: 1, alignment: 1 << 44) == 1 << 44)
        #expect(map.highestGap(pages: 1, alignment: 1 << 44) == 1 << 44)
        #expect(map.lowestGap(pages: 1, alignment: 1 << 63) == nil && map.highestGap(pages: 1, alignment: 1 << 63) == nil)
        #expect(map.highestGap(pages: 5, below: 14) == nil && map.highestGap(pages: 5, below: 15) == 10)
        #expect(map.lowestGap(pages: 5, below: 14) == nil && map.lowestGap(pages: 5, below: 15) == 10)
    }

    @Test func joinsOnBothSidesAtOnce() throws {
        let tally = Tally()
        var map = EntryMap<Piece>(first: 0, end: 100)
        var joined = JoinedEntries<Piece>()
        for first in [UInt64(10), 30, 20] {
            var spares = try makeSpares(1)
            map.insert(Piece(offset: first, tally), at: span(first, first + 10), &spares, joined: &joined)
        }
        #expect(map.count == 1 && joined.count == 2 && tally.live == 3)
        #expect(contents(map).map(\.0) == [span(10, 40)])
        while joined.popFirst() != nil {}
        #expect(tally.live == 1)

        // A range in the middle gets another value, and gets the old one again.
        var spares = try makeSpares(2)
        map.changeEntries(in: span(15, 25), &spares, joined: &joined) { _, piece in piece.value = 1 }
        #expect(contents(map).map(\.0) == [span(10, 15), span(15, 25), span(25, 40)])
        spares = try makeSpares(2)
        map.changeEntries(in: span(15, 25), &spares, joined: &joined) { _, piece in piece.value = 0 }
        #expect(contents(map).map(\.0) == [span(10, 40)])
        #expect(joined.count == 2 && map.isSound())
    }

    @Test func aCutInTheMiddleOfOne() throws {
        let tally = Tally()
        let before = Heap.live
        do {
            var map = EntryMap<Piece>(first: 0, end: 100)
            var joined = JoinedEntries<Piece>()
            var removed = RemovedEntries<Piece>()
            var spares = try makeSpares(3)
            map.insert(Piece(offset: 100, tally), at: span(10, 40), &spares, joined: &joined)
            map.cut(span(20, 30), &spares, into: &removed)
            #expect(spares.count == 0 && map.count == 2 && removed.count == 1)
            let middle = removed.popFirst()!
            #expect(middle.pages == span(20, 30) && middle.entry.offset == 110)
            #expect(removed.popFirst() == nil && removed.isEmpty && joined.popFirst() == nil && joined.isEmpty)
            #expect(contents(map).map(\.1.offset) == [100, 120])
        }
        #expect(tally.live == 0 && Heap.live == before)
    }

    /// Entries of one page that are removed and put elsewhere, with no memory to be had.
    @Test func removesAndPutsBackWithoutMemory() throws {
        let tally = Tally()
        do {
            var map = EntryMap<Piece>(first: 0, end: 1000)
            var joined = JoinedEntries<Piece>()
            for page in 0..<100 as Range<UInt64> {
                var spares = try SpareNodes<Piece>(1)
                map.insert(Piece(kind: Piece.alone, offset: page, tally), at: span(2 * page, 2 * page + 1), &spares,
                           joined: &joined)
            }
            Heap.left = 0
            defer { Heap.left = -1 }
            var removed = RemovedEntries<Piece>()
            let isGap = map.remove(at: 1, into: &removed)
            #expect(!isGap)
            for page in 0..<100 as Range<UInt64> {
                let isThere = map.remove(at: 2 * page, into: &removed)
                #expect(isThere)
                var seen: UInt64 = 1000
                let isBack = map.insert(&removed, at: span(999 - page, 1000 - page), joined: &joined) { seen = $0.offset }
                #expect(isBack && seen == page)
                let isSound = map.isSound()
                #expect(isSound)
            }
            let count = map.count, isEmpty = removed.isEmpty
            #expect(count == 100 && isEmpty)
            let isNone = map.insert(&removed, at: span(1, 2), joined: &joined) { _ in }
            #expect(!isNone)
        }
        #expect(tally.live == 0)
    }

    @Test func eachSpareInTurn() {
        let before = Heap.live
        for number in 0..<3 {
            Heap.left = number
            #expect(throws: Errno.ENOMEM) { _ = try makeSpares(3) }
            #expect(Heap.live == before)
        }
        Heap.left = -1
        #expect(throws: Never.self) { _ = try makeSpares(3) }
        #expect(Heap.live == before)
    }

    /// Many entries, made in the worst order for a tree that is not balanced, searched, cut
    /// and ended on a stack of 64 KiB.
    @Test func manyEntriesOnASmallStack() {
        let before = Heap.live
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let tally = Tally()
            do {
                var map = EntryMap<Piece>(first: 0, end: 1 << 45)
                var joined = JoinedEntries<Piece>()
                for number in 0..<UInt64(100_000) {
                    guard var spares = try? SpareNodes<Piece>(1) else { break }
                    map.insert(Piece(tally), at: span(number * 3, number * 3 + 2), &spares, joined: &joined)
                }
                #expect(map.count == 100_000 && map.isSound())
                // An AVL tree of so many is at most this high.
                #expect(map.root.node.height <= 23)
                #expect(map.lowestGap(pages: 2) == 299_999)
                #expect(map.lowestGap(pages: 1, atOrAbove: 1000) == 1001)
                var removed = RemovedEntries<Piece>()
                if var spares = try? SpareNodes<Piece>(2) {
                    map.cut(span(30_000, 60_000), &spares, into: &removed)
                }
                #expect(removed.count == 10_000 && map.count == 90_000 && map.isSound())
                #expect(map.lowestGap(pages: 100) == 29_999)
                #expect(map.highestGap(pages: 100, below: 100_000) == 59_900)
                _ = consume removed
                #expect(tally.live == 90_000)
            }
            #expect(tally.live == 0)
            done.signal()
        }
        thread.stackSize = 64 * 1024
        thread.start()
        done.wait()
        #expect(Heap.live == before)
    }

    // What the interface refuses. Each runs in a process of its own, which the panic ends.

    @Test func refusesAnOverlap() async {
        await #expect(processExitsWith: .exitCode(70)) {
            var map = EntryMap<Piece>(first: 0, end: 100)
            var joined = JoinedEntries<Piece>()
            var spares = try SpareNodes<Piece>(3)
            let tally = Tally()
            map.insert(Piece(tally), at: span(10, 20), &spares, joined: &joined)
            map.insert(Piece(tally), at: span(19, 30), &spares, joined: &joined)
        }
    }

    @Test func refusesPagesOutside() async {
        await #expect(processExitsWith: .exitCode(70)) {
            var map = EntryMap<Piece>(first: 10, end: 100)
            var joined = JoinedEntries<Piece>()
            var spares = try SpareNodes<Piece>(1)
            map.insert(Piece(Tally()), at: span(9, 20), &spares, joined: &joined)
        }
        await #expect(processExitsWith: .exitCode(70)) {
            var map = EntryMap<Piece>(first: 10, end: 100)
            var removed = RemovedEntries<Piece>()
            var spares = try SpareNodes<Piece>(2)
            map.cut(span(50, 101), &spares, into: &removed)
        }
    }

    /// Also when the cut would not need them this time.
    @Test func refusesTooFewSpares() async {
        await #expect(processExitsWith: .exitCode(70)) {
            var map = EntryMap<Piece>(first: 0, end: 100)
            var removed = RemovedEntries<Piece>()
            var spares = try SpareNodes<Piece>(1)
            map.cut(span(10, 20), &spares, into: &removed)
        }
    }
}

@Suite struct PageSpanTests {
    /// Against sets of numbers.
    @Test func spansMeet() {
        for a in UInt64(0)..<5 { for m in UInt64(1)..<5 { for b in UInt64(0)..<8 { for n in UInt64(1)..<5 {
            let one = PageSpan(first: a, count: m), two = PageSpan(first: b, count: n)
            let common = Set(a..<a + m).intersection(b..<b + n)
            let found = one.intersection(two)
            #expect(found.map { Set($0.first..<$0.end) } ?? [] == common && found == two.intersection(one))
            #expect(one.contains(b) == (a..<a + m).contains(b))
        } } } }
    }
}
