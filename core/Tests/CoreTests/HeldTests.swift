// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Testing

@Suite struct HeldTests {
    private static let ranks: [LockRank] = [
        .kernelAddresses, .kernelPageTables, .processTree, .process, .vnodeTable, .object, .memoryObject, .spaceTables,
        .mappingLists, .enders, .zone, .magazineZone, .frames, .lending, .timers, .runQueue, .threadList, .console,
    ]

    /// Each rank against each: so no two of them share a bit.
    @Test func ranksGoUp() {
        for (first, low) in Self.ranks.enumerated() {
            #expect(low.rawValue % 2 == 0)
            for (second, high) in Self.ranks.enumerated() {
                var held = HeldRanks()
                #expect(held.take(low.rawValue) == nil)
                let allowsTwo = low == .runQueue || low == .memoryObject
                let isAllowed = second > first || second == first && allowsTwo
                #expect(held.take(high.rawValue) == (isAllowed ? nil : low.rawValue), "\(low), then \(high)")
            }
        }
    }

    @Test(arguments: [LockRank.runQueue, .memoryObject]) func twoButNotThree(_ rank: LockRank) {
        var held = HeldRanks()
        #expect(held.take(rank.rawValue) == nil && held.take(rank.rawValue) == nil)
        #expect(held.take(rank.rawValue) == rank.rawValue)
        held.release(rank.rawValue)
        #expect(held.take(rank.rawValue) == nil)
        held.release(rank.rawValue)
        held.release(rank.rawValue)
        #expect(held.take(LockRank.kernelAddresses.rawValue) == nil, "nothing is left")
    }

    @Test func releasedInAnyOrder() {
        var held = HeldRanks()
        #expect(held.take(24) == nil && held.take(26) == nil && held.take(30) == nil)
        held.release(26)
        #expect(held.take(28) == 30)
        held.release(30)
        #expect(held.take(26) == nil)
    }

    @Test func whatSleepsIsTakenInOrder() {
        var held = HeldLocks()
        #expect(held.take(.range, 1) == nil && held.take(.vnode, 2) == nil)
        #expect(held.take(.vnode, 3) == nil, "a file in a directory")
        #expect(held.take(.mounts, 4) == .order(held: .vnode))
        #expect(held.take(.vnode, 2) == .takenTwice)
        #expect(held.take(.spaceMap, 5) == nil)
        #expect(held.take(.spaceMap, 6) == .order(held: .spaceMap))
        #expect(held.count == 4 && held.count(of: .vnode) == 2 && held.holds(from: .filesystem))
        #expect(held.release(2) && !held.release(2) && held.holds(3) && !held.holds(2))
        #expect(held.release(5) && held.release(3) && !held.holds(from: .mounts) && held.holds(from: .offset))
        #expect(held.release(1) && held.count == 0)
    }

    /// What is had without waiting may be in any order, and counts for whatever is waited for.
    @Test func whatIsOnlyTried() {
        var held = HeldLocks()
        #expect(held.take(.vnode, 1) == nil && held.note(.writeSection, 2) == nil)
        #expect(held.note(.vnode, 1) == .takenTwice)
        #expect(held.take(.range, 3) == .order(held: .vnode))
    }

    /// One without an order is held alone, though it may be taken under any.
    @Test func whatHasNoOrder() {
        var held = HeldLocks()
        #expect(held.isEmpty && held.take(.vnode, 1) == nil)
        held.noteUnordered()
        #expect(held.take(.spaceMap, 2) == .unordered)
        #expect(held.note(.spaceMap, 2) == nil, "it was not waited for")
        #expect(held.release(1) && held.release(2) && held.count == 0 && !held.isEmpty)
        #expect(held.releaseUnordered() && held.isEmpty && !held.releaseUnordered())
        #expect(held.take(.spaceMap, 2) == nil)
    }

    @Test func thereIsRoomForSixteen() {
        var held = HeldLocks()
        for number in 1...UInt64(HeldLocks.capacity) { #expect(held.take(.vnode, number) == nil) }
        #expect(held.take(.vnode, 100) == .tooMany)
        // From the first on, so that the others move.
        for number in 1...UInt64(HeldLocks.capacity) { #expect(held.release(number) == true) }
        #expect(held.count == 0)
    }

    /// A copy to or from a program may fault: a file's offset and a range of it may be held,
    /// and nothing later, nor a lock without an order.
    @Test func programMemory() {
        var held = HeldLocks()
        #expect(held.allowsProgramMemory)
        let offset = held.take(.offset, 1), range = held.take(.range, 2)
        #expect(offset == nil && range == nil)
        #expect(held.allowsProgramMemory)
        for order: SleepOrder in [.mounts, .writeSection, .renames, .vnode, .filesystem, .spaceMap] {
            let refusal = held.take(order, 3)
            #expect(refusal == nil)
            #expect(!held.allowsProgramMemory, "\(order)")
            let released = held.release(3)
            #expect(released)
        }
        held.noteUnordered()
        #expect(!held.allowsProgramMemory)
        let released = held.releaseUnordered()
        #expect(released)
        #expect(held.allowsProgramMemory)
    }
}
