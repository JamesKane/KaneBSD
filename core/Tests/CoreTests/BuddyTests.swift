// SPDX-License-Identifier: BSD-2-Clause
import Core
import Testing

private final class Records: BuddyStore {
    var orders: [UInt8?]
    var nexts: [UInt32]
    var previouses: [UInt32]
    init(_ count: Int) {
        orders = Array(repeating: nil, count: count)
        nexts = Array(repeating: 0, count: count)
        previouses = nexts
    }
    func freeOrder(_ unit: UInt32) -> UInt8? { orders[Int(unit)] }
    func setFreeOrder(_ unit: UInt32, _ order: UInt8?) { orders[Int(unit)] = order }
    func next(_ unit: UInt32) -> UInt32 { nexts[Int(unit)] }
    func setNext(_ unit: UInt32, _ to: UInt32) { nexts[Int(unit)] = to }
    func previous(_ unit: UInt32) -> UInt32 { previouses[Int(unit)] }
    func setPrevious(_ unit: UInt32, _ to: UInt32) { previouses[Int(unit)] = to }
}

/// So that a failure comes again.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ state >> 31) &* 0x9e37_79b9_7f4a_7c15
    }
}

@Suite struct BuddyTests {
    /// Against a map of units: no unit is given twice, a refusal is right, and in the end
    /// everything has joined again.
    @Test(arguments: 1...8) func randomTakingAndGiving(_ seed: UInt64) {
        let largest: UInt8 = 6
        let units = 4 << Int(largest)
        var numbers = Numbers(state: seed)
        var buddy = Buddy(Records(units), largestOrder: largest)
        // The first and the last few are not there, so not all blocks can be whole.
        buddy.give(from: 3, count: UInt32(units - 8))
        let whole = buddy.freeUnits
        #expect(whole == UInt64(units - 8))
        var isUsed = Array(repeating: true, count: units)
        for unit in 3..<(units - 5) { isUsed[unit] = false }
        var held: [(unit: UInt32, order: UInt8)] = []

        func hasFree(_ order: UInt8) -> Bool {
            stride(from: 0, to: units, by: 1 << Int(order)).contains { start in
                !isUsed[start..<(start + 1 << Int(order))].contains(true)
            }
        }
        for _ in 0..<5000 {
            if held.isEmpty || Bool.random(using: &numbers) {
                let order = UInt8.random(in: 0...largest, using: &numbers)
                let expected = hasFree(order)
                let unit = buddy.take(order)
                #expect((unit != nil) == expected)
                guard let unit else { continue }
                let range = Int(unit)..<(Int(unit) + 1 << Int(order))
                #expect(Int(unit) % (1 << Int(order)) == 0 && !isUsed[range].contains(true))
                for part in range { isUsed[part] = true }
                held.append((unit, order))
            } else {
                let block = held.remove(at: Int.random(in: held.indices, using: &numbers))
                for part in Int(block.unit)..<(Int(block.unit) + 1 << Int(block.order)) { isUsed[part] = false }
                buddy.give(block.unit, block.order)
            }
            #expect(buddy.freeUnits == UInt64(isUsed.filter { !$0 }.count))
        }
        for block in held { buddy.give(block.unit, block.order) }
        #expect(buddy.freeUnits == whole)
        // Two of the four largest blocks are whole.
        #expect(buddy.take(largest) != nil && buddy.take(largest) != nil && buddy.take(largest) == nil)
    }

    @Test func partsOfABlockMayComeBack() {
        var buddy = Buddy(Records(16), largestOrder: 4)
        buddy.give(0, 4)
        #expect(buddy.take(4) == 0 && buddy.take(0) == nil && buddy.take(5) == nil)
        buddy.give(from: 5, count: 11)
        buddy.give(from: 0, count: 5)
        #expect(buddy.take(4) == 0)
    }
}
