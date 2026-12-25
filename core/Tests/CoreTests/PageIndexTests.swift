// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

@Suite struct PageIndexTests {
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var value = state
            value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
            return value ^ value >> 31
        }
    }

    private static let limit = PageNode.pageLimit

    /// A page of any size of tree, often near another or at an end.
    private func page(_ random: inout Random, _ known: [UInt64: PageSlot]) -> UInt64 {
        switch Int.random(in: 0..<6, using: &random) {
        case 0:
            let edges: [UInt64] = [0, 1, 63, 64, 65, 4095, 4096, Self.limit - 1, Self.limit - 64, 1 << 51, 1 << 48]
            return edges.randomElement(using: &random)!
        case 1: if let near = known.keys.sorted().randomElement(using: &random) {
            return min(near &+ UInt64.random(in: 0..<70, using: &random), Self.limit - 1)
        }
        default: break
        }
        return UInt64.random(in: 0..<1 << UInt64.random(in: 1...52, using: &random), using: &random)
    }

    @Test(arguments: [(seed: 1, fail: 0), (seed: 2, fail: 0), (seed: 3, fail: 2), (seed: 4, fail: 3), (seed: 5, fail: 7),
                      (seed: 6, fail: 17), (seed: 7, fail: 1)])
    func againstADictionary(seed: Int, fail: Int) {
        let objects = HostObjects()
        var random = Random(state: UInt64(seed))
        do {
            let index = PageIndex(HostNodes(objects: objects))
            var model: [UInt64: PageSlot] = [:]
            objects.failEvery = fail
            var frame: UInt32 = 0
            for step in 0..<3000 {
                let page = page(&random, model)
                switch Int.random(in: 0..<10, using: &random) {
                case 0, 1, 2, 3:
                    let before = objects.nodes
                    do throws(Errno) {
                        try index.makePlace(page)
                        var slot = PageSlot.empty
                        slot.claim()
                        frame += 1
                        if Bool.random(using: &random) { slot.fill(frame) }
                        index.set(page, slot)
                        model[page] = slot
                    } catch {
                        #expect(error == .ENOMEM && objects.nodes == before)
                        #expect(index.slot(page) == model[page] ?? .empty)
                    }
                case 4, 5:
                    if let taken = model.keys.sorted().randomElement(using: &random) {
                        index.set(taken, .empty)
                        model[taken] = nil
                    }
                case 6:
                    let other = self.page(&random, model)
                    index.trim(min(page, other)..<max(page, other))
                default:
                    let end = Bool.random(using: &random) ? UInt64.max : self.page(&random, model)
                    let expected = model.keys.filter { $0 >= page && $0 < end }.min()
                    #expect(index.next(page, before: end) == expected, "seed \(seed), step \(step), page \(page)")
                }
                #expect(index.slot(page) == model[page] ?? .empty)
                if step % 100 == 0 {
                    var found: [UInt64] = [], at: UInt64 = 0
                    while let next = index.next(at, before: .max) {
                        found.append(next)
                        #expect(index.slot(next) == model[next])
                        at = next + 1
                    }
                    #expect(found == model.keys.sorted())
                }
            }
            for page in model.keys { index.set(page, .empty) }
            index.trim(0..<Self.limit)
            #expect(objects.nodes.isEmpty)
            objects.failEvery = 0
            // And with nodes left, which its end gives back.
            for page: UInt64 in [0, Self.limit - 1, 12345] {
                do throws(Errno) { try index.makePlace(page) } catch { Issue.record("no memory") }
            }
            #expect(!objects.nodes.isEmpty)
        }
        #expect(objects.nodes.isEmpty)
    }

    /// Each allocation of one place fails in turn, from each height of the tree.
    @Test func aPlaceIsMadeWholeOrNotAtAll() throws {
        for first: UInt64? in [nil, 0, 70, 1 << 30, Self.limit - 1] {
            for page: UInt64 in [0, 63, 64, 4096, 1 << 40, Self.limit - 1] {
                var fail = 1
                while true {
                    let objects = HostObjects()
                    let index = PageIndex(HostNodes(objects: objects))
                    var one = PageSlot.empty
                    one.claim()
                    if let first {
                        try index.makePlace(first)
                        index.set(first, one)
                    }
                    let before = objects.nodes
                    objects.failEvery = fail
                    var isMade = true
                    do throws(Errno) { try index.makePlace(page) } catch { isMade = false }
                    objects.failEvery = 0
                    if let first { #expect(index.slot(first) == one && index.next(0, before: .max) == first) }
                    if isMade { break }
                    #expect(objects.nodes == before)
                    fail += 1
                }
            }
        }
    }

    /// Only the nodes of the range are looked at, so those behind it stay.
    @Test func trimLeavesWhatIsBehind() throws {
        let objects = HostObjects()
        let index = PageIndex(HostNodes(objects: objects))
        for page: UInt64 in [0, 64, 128] { try index.makePlace(page) }
        #expect(objects.nodes.count == 4)
        index.trim(64..<128)
        #expect(objects.nodes.count == 3)
        index.trim(0..<Self.limit)
        #expect(objects.nodes.isEmpty)
    }

    @Test func trimKeepsWhatIsBelow() throws {
        let objects = HostObjects()
        let index = PageIndex(HostNodes(objects: objects))
        var one = PageSlot.empty
        one.claim()
        try index.makePlace(1)
        index.set(1, one)
        try index.makePlace(1 << 36)
        index.trim(2..<Self.limit)
        // One node for page 1: the tree has shrunk again.
        #expect(objects.nodes.count == 1 && index.slot(1) == one && index.next(0, before: .max) == 1)
        index.set(1, .empty)
        index.trim(0..<Self.limit)
        #expect(objects.nodes.isEmpty)
    }
}
