// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Maps
import Synchronization

// Maps of ranges of pages, with the kernel's own memory (docs/lld/address-spaces.md, The map).

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private let live = Atomic<Int>(0)

private struct Stretch: MapEntry, ~Copyable {
    var offset: UInt64

    init(offset: UInt64) {
        self.offset = offset
        live.wrappingAdd(1, ordering: .relaxed)
    }

    deinit { live.wrappingSubtract(1, ordering: .relaxed) }

    mutating func split(after pages: UInt64) -> Stretch { Stretch(offset: offset + pages) }

    borrowing func continues(into next: borrowing Stretch, after pages: UInt64) -> Bool { next.offset == offset + pages }
}

/// Two pages at every third, so that none touches the next.
private func fill(_ map: inout EntryMap<Stretch>, _ joined: inout JoinedEntries<Stretch>, _ number: UInt64) throws(Errno) {
    for index in 0..<number {
        var spares = try SpareNodes<Stretch>(1)
        map.insert(Stretch(offset: index * 3), at: PageSpan(first: index * 3, count: 2), &spares, joined: &joined)
    }
}

private func testMap() throws(Errno) -> Bool {
    let top: UInt64 = 1 << 35
    var map = EntryMap<Stretch>(first: 0, end: top)
    var joined = JoinedEntries<Stretch>()
    var removed = RemovedEntries<Stretch>()
    try fill(&map, &joined, 2000)
    var isRight = map.count == 2000 && map.lowestGap(pages: 1) == 2 && map.lowestGap(pages: 2) == 5999
        && map.lowestGap(pages: 1, atOrAbove: 100, alignment: 16) == 128 && map.highestGap(pages: 1) == top - 1
        && map.highestGap(pages: 1, below: 3000) == 2999

    var spares = try SpareNodes<Stretch>()
    map.cut(PageSpan(first: 300, end: 601), &spares, into: &removed)
    // The last one cut had one page of two inside.
    isRight = isRight && removed.count == 101 && map.count == 1900 && map.lowestGap(pages: 100) == 299
    var pages: UInt64 = 0
    removed.forEach { range, _ in pages += range.count }
    isRight = isRight && pages == 201

    // The gap is filled with what continues both sides but one page: they join into one.
    map.insert(Stretch(offset: 299), at: PageSpan(first: 299, end: 601), &spares, joined: &joined)
    isRight = isRight && joined.count == 2 && map.count == 1899
    let range = map.withEntry(at: 450) { range, stretch in stretch.offset == range.first ? range.count : 0 }
    isRight = isRight && range == 305
    // Each of the other changes and looks, so that the build's checks see all of the map.
    spares = try SpareNodes<Stretch>()
    map.split(at: 400, &spares)
    isRight = isRight && map.count == 1900
    _ = map.updateEntry(at: 400) { _, stretch in stretch.offset += 1 }
    _ = map.updateEntry(atOrAfter: 400) { _, stretch in stretch.offset -= 1 }
    map.join(PageSpan(first: 400, end: 401), into: &joined)
    isRight = isRight && map.count == 1899
    spares = try SpareNodes<Stretch>()
    // Shifts the middle away from its neighbours and back, which splits and joins.
    map.changeEntries(in: PageSpan(first: 350, end: 360), &spares, joined: &joined) { _, stretch in stretch.offset += 1 }
    isRight = isRight && map.count == 1901
    spares = try SpareNodes<Stretch>()
    map.changeEntries(in: PageSpan(first: 350, end: 360), &spares, joined: &joined) { _, stretch in stretch.offset -= 1 }
    var seen = 0
    map.forEach(in: PageSpan(first: 0, end: 9)) { _, _ in seen += 1 }
    map.forEach { _, _ in seen += 1 }
    isRight = isRight && map.count == 1899 && seen == 1902
    isRight = isRight && map.withEntry(atOrAfter: 2) { range, _ in range.first } == 3
    // What has left the map is ended one at a time.
    while removed.popFirst() != nil {}
    while joined.popFirst() != nil {}
    isRight = isRight && live.load(ordering: .relaxed) == map.count
    return isRight
}

/// The second spare is refused, and the first is given back.
private func testWithoutMemory() -> Bool {
    failAllocations(2)
    var error: Errno?
    do throws(Errno) { _ = try SpareNodes<Stretch>() } catch let thrown { error = thrown }
    let refused = refusedAllocations()
    failAllocations(0)
    return refused == 1 && error == .ENOMEM
}

@inline(never) func testMaps() {
    var isRight = false
    do throws(Errno) { isRight = try testMap() } catch { isRight = false }
    // The relaxed load is enough: only this thread has made and ended them.
    report("maps of pages", isRight && live.load(ordering: .relaxed) == 0)
    report("maps without memory", testWithoutMemory() && live.load(ordering: .relaxed) == 0)
}
