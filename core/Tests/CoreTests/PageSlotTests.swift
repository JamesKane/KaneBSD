// SPDX-License-Identifier: BSD-2-Clause
import Arch
@testable import Core
import Testing

@Suite struct PageSlotTests {
    @Test func aPageComesAndGoes() {
        var slot = PageSlot.empty
        #expect(slot.rawValue == 0 && slot.state == .empty && !slot.isBusy)
        slot.claim()
        #expect(slot.state == .claimed && slot.isBusy)
        slot.giveUp()
        #expect(slot == .empty)
        slot.claim()
        slot.fill(.max)
        #expect(slot.state == .resident(frame: .max, readers: 1) && !slot.isBusy)
        let read = slot.read()
        #expect(read == .max && slot.state == .resident(frame: .max, readers: 2))
        var isLast = slot.endRead()
        #expect(!isLast)
        let leaving = slot.leave()
        #expect(leaving == .max && slot.state == .leaving(frame: .max, readers: 1) && slot.isBusy)
        isLast = slot.endRead()
        #expect(isLast && slot.state == .leaving(frame: .max, readers: 0))
        let removed = slot.remove()
        #expect(removed == .max && slot == .empty)
    }

    /// Frame 0 is a frame like others, and many readers do not reach into its number.
    @Test(arguments: [0, 1, 0x1234_5678, UInt32.max]) func fieldsDoNotTouch(_ frame: UInt32) {
        let limit = PageSlot.readerLimit
        for readers in [0, 1, limit - 1, limit] {
            let bits = UInt64(readers) << 2 | UInt64(frame) << 32
            #expect(PageSlot(rawValue: 2 | bits).state == .resident(frame: frame, readers: readers))
            #expect(PageSlot(rawValue: 3 | bits).state == .leaving(frame: frame, readers: readers))
        }
        var slot = PageSlot(rawValue: 2 | UInt64(limit - 1) << 2 | UInt64(frame) << 32)
        let read = slot.read()
        #expect(read == frame && slot.state == .resident(frame: frame, readers: limit))
    }

    @Test func collapseMovesAPage() {
        var back = PageSlot.empty, front = PageSlot.empty
        back.claim()
        back.fill(7)
        _ = back.endRead()
        front.move(from: &back)
        #expect(front.state == .resident(frame: 7, readers: 0) && back == .empty)
    }
}

@Suite struct MapEntryTests {
    @Test func protectionsAreSets() {
        for one in UInt8(0)...7 {
            let first = Protection(rawValue: one)!
            #expect(first.allows(.read) == (one & 1 != 0) && first.allows(.write) == (one & 2 != 0)
                && first.allows(.execute) == (one & 4 != 0))
            for two in UInt8(0)...7 {
                let second = Protection(rawValue: two)!
                #expect(first.union(second).rawValue == one | two && first.intersection(second).rawValue == one & two)
                #expect(first.contains(second) == (one | two == one))
            }
        }
        #expect(Protection(rawValue: 8) == nil && Protection(rawValue: 0x81) == nil)
    }

    /// Against sets of numbers.
    @Test func rangesOfPagesMeet() {
        for a in UInt64(0)..<5 { for m in UInt64(1)..<5 { for b in UInt64(0)..<8 { for n in UInt64(1)..<5 {
            let one = UserPages(first: a, count: m), two = UserPages(first: b, count: n)
            let common = Set(a..<a + m).intersection(b..<b + n)
            let found = one.intersection(two)
            #expect(found.map { Set($0.first..<$0.end) } ?? [] == common && found == two.intersection(one))
            #expect(one.contains(b) == (a..<a + m).contains(b))
        } } } }
        #expect(UserPages(first: 3, count: 1).address == 3 << 12)
    }
}
