// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The mappings of a frame: one record for each page-table entry that names it
// (docs/lld/address-spaces.md, Mappings of a frame). The head of the list is in the frame's
// record, new records go to the head, and 256 locks by frame number guard the lists.
//
// A record names its space and keeps no reference to it. The space is alive all the same:
// its end takes every record of its out, under the list's lock, before the owner drops the
// space's reference. So whoever finds a record under that lock may take a reference there.

/// The words of a record, which is 32 bytes.
private enum RecordWord {
    static var space: Int { 0 }
    static var page: Int { 1 }
    static var next: Int { 2 }
    static var previous: Int { 3 }
}

extension SpaceWorld {
    /// Under the list's lock, as all here that touches a record.
    func link(_ record: UInt64, _ frame: UInt32, _ space: SpaceRef, _ page: UInt64) {
        var (first, last) = mappings(frame)
        store(record: record, RecordWord.space, space.rawValue)
        store(record: record, RecordWord.page, page)
        store(record: record, RecordWord.next, first)
        store(record: record, RecordWord.previous, 0)
        if first != 0 { store(record: first, RecordWord.previous, record) }
        first = record
        if last == 0 { last = record }
        setMappings(frame, first: first, last: last)
    }

    /// Takes out the record of `space` and `page`, and gives it back. The search is as long
    /// as the page has sharers, as stock's.
    func unlink(_ frame: UInt32, _ space: SpaceRef, _ page: UInt64) {
        var (first, last) = mappings(frame)
        var record = first
        while record != 0 {
            if load(record: record, RecordWord.space) == space.rawValue && load(record: record, RecordWord.page) == page { break }
            record = load(record: record, RecordWord.next)
        }
        if record == 0 { panic("frame \(frame) has no record of page \(hex: page) of space \(hex: space.rawValue)") }
        let next = load(record: record, RecordWord.next), previous = load(record: record, RecordWord.previous)
        if previous != 0 { store(record: previous, RecordWord.next, next) } else { first = next }
        if next != 0 { store(record: next, RecordWord.previous, previous) } else { last = previous }
        setMappings(frame, first: first, last: last)
        giveRecord(record)
    }

    /// Whether the list has a record of this page. Under the list's lock.
    func isLinked(_ frame: UInt32, _ space: SpaceRef, _ page: UInt64) -> Bool {
        var record = mappings(frame).first
        while record != 0 {
            if load(record: record, RecordWord.space) == space.rawValue && load(record: record, RecordWord.page) == page { return true }
            record = load(record: record, RecordWord.next)
        }
        return false
    }

    private func countMappings(_ frame: UInt32) -> Int {
        var count = 0
        var record = mappings(frame).first
        while record != 0 {
            count += 1
            record = load(record: record, RecordWord.next)
        }
        return count
    }

    /// Takes away the mappings of `frame` that there are now (Mappings of a frame). The
    /// caller is a reader of the frame's slot, or has marked it as leaving, so the frame
    /// stays. It holds no spin lock. When this returns, none of those page tables names the
    /// frame, and no CPU remembers that one did.
    ///
    /// Other chains may add mappings meanwhile, at the head. So at most as many are taken,
    /// from the tail, as there were at the start.
    public func removeAllMappings(_ frame: UInt32, _ context: inout Sleepable) {
        var left = withMappingList(frame, &context) { _ in countMappings(frame) }
        while left > 0 {
            var space = SpaceRef(0)
            var page: UInt64 = 0
            withMappingList(frame, &context) { _ in
                let last = mappings(frame).last
                if last == 0 { return }
                space = SpaceRef(load(record: last, RecordWord.space))
                page = load(record: last, RecordWord.page)
                refer(to: space)
            }
            if space.rawValue == 0 { break }
            let isCleared = self[space: space].withLock(&context) { tables, spinning in
                // Gone, or a number that another left there: its record is out already.
                if tables.isEnded { return false }
                switch tables.table.entry(page) {
                case .page(let found, _, _) where found == frame:
                    takeOut(tables, space, page, frame, &spinning)
                    return true
                case .kept(let found) where found == frame:
                    // With its record in the list it is not valid yet, and goes at once.
                    // Without, another clears it, and has a hold.
                    if withMappingList(frame, &spinning, { _ in isLinked(frame, space, page) }) {
                        dropPending(tables, space, page, frame, &spinning)
                    }
                    return false
                default: return false
                }
            }
            if isCleared {
                shootDown(page, pages: 1, of: space, &context)
                finishRemoval(space, frame, &context)
            }
            release(space)
            left -= 1
        }
        // A hold is left when another has taken a mapping out and is not done with its
        // shoot-down, so some CPU may still use it. Which space it is, nobody says: every
        // CPU forgets everything. It is rare, and waiting for the other could be long.
        if withMappingList(frame, &context, { _ in holds(frame) != 0 }) { shootDownAll(&context) }
    }
}
