// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

/// Rights as a set of numbered bits: 0 to 56 of the first word, 100 to 156 of the second.
private func set(_ first: UInt64, _ second: UInt64) -> Set<Int> {
    var bits: Set<Int> = []
    for bit in 0..<57 {
        if first & (1 << bit) != 0 { bits.insert(bit) }
        if second & (1 << bit) != 0 { bits.insert(100 + bit) }
    }
    return bits
}
private func set(_ rights: CapabilityRights) -> Set<Int> { set(rights.first, rights.second) }

/// The marks of the words stay what they were.
private func isMarked(_ rights: CapabilityRights) -> Bool {
    rights.first >> 57 == 1 && rights.second >> 57 == 2
}

private func words(_ constant: UInt64) -> (UInt64, UInt64) {
    constant >> 57 == 1 ? (constant, 1 << 58) : (1 << 57, constant)
}

@Suite struct Rights {
    @Test func valuesAreStocks() {
        #expect(stockRights.count > 80)
        for (rights, constant) in stockRights {
            let (first, second) = words(constant)
            #expect(rights.first == first && rights.second == second)
        }
        #expect(CapabilityRights.all.first == stockAllRights.0 && CapabilityRights.all.second == stockAllRights.1)
        #expect(set(.none).isEmpty && isMarked(.none) && CapabilityRights.none.isEmpty)
    }

    @Test func everyPair() {
        let all = stockRights.map(\.0) + [.none, .all]
        for left in all {
            for right in all {
                let contains = left.contains(right)
                #expect(contains == set(right).isSubset(of: set(left)))
                #expect((left == right) == (set(left) == set(right)))

                var merged = left
                merged.merge(right)
                #expect(set(merged) == set(left).union(set(right)) && isMarked(merged))
                #expect(merged == left | right)
                var removed = left
                removed.remove(right)
                #expect(set(removed) == set(left).subtracting(set(right)) && isMarked(removed))
                #expect(removed.isEmpty == set(removed).isEmpty)
                var common = left
                common.intersect(right)
                #expect(set(common) == set(left).intersection(set(right)) && isMarked(common))

                let allowed: Errno? = set(right).isSubset(of: set(left)) ? nil : .ENOTCAPABLE
                #expect(errno { () throws(Errno) in try left.require(right) } == allowed)
                var limited = left
                #expect(errno { () throws(Errno) in try limited.limit(to: right) } == allowed)
                #expect(limited == (allowed == nil ? right : left))
            }
        }
    }

    /// Words from a program: every one bit added to or taken from no rights and all of them.
    @Test func wordsFromAProgram() {
        let (all0, all1) = stockAllRights
        for base in [(UInt64(1) << 57, UInt64(1) << 58), (all0, all1)] {
            for bit in -1..<64 {
                for word in 0..<2 {
                    var first = base.0
                    var second = base.1
                    if bit >= 0 {
                        if word == 0 { first ^= 1 << bit } else { second ^= 1 << bit }
                    }
                    let isValid = first & ~all0 == 0 && second & ~all1 == 0
                        && first >> 57 == 1 && second >> 57 == 2
                    let rights = CapabilityRights(first: first, second: second)
                    #expect((rights != nil) == isValid, "\(first) \(second)")
                    if let rights { #expect(rights.first == first && rights.second == second) }
                }
            }
        }
        // The two words the wrong way round.
        #expect(CapabilityRights(first: 1 << 58, second: 1 << 57) == nil)
    }
}
