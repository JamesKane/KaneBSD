// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Processes

@Suite struct Ids {
    @Test func inOrderAndThenFromTwo() throws {
        var ids = try ProcessIds<Int, Int>(limit: 300)
        ids.mark(.process, 0)
        for expected: Int32 in 1..<300 { if try ids.reserve() != expected { Issue.record("\(expected)") } }
        #expect(throws: Errno.EAGAIN) { try ids.reserve() }
        ids.clear(.process, 1)
        // 1 is not given out again: a wrap begins at 2.
        #expect(throws: Errno.EAGAIN) { try ids.reserve() }
        ids.clear(.process, 250)
        ids.clear(.process, 7)
        let first = try ids.reserve(), second = try ids.reserve()
        #expect(first == 7 && second == 250)
    }

    @Test func eachMarkKeepsANumber() throws {
        var ids = try ProcessIds<Int, Int>(limit: 300)
        ids.mark(.group, 1)
        ids.mark(.session, 2)
        ids.joinSubtree(3)
        ids.joinSubtree(3)
        ids.mark(.group, 4)
        let number = try ids.reserve()
        #expect(number == 5)
        ids.leaveSubtree(3)
        let isKept = ids.isTaken(3)
        ids.leaveSubtree(3)
        let isFree = !ids.isTaken(3)
        #expect(isKept && isFree)
        let areMarks = !ids.has(.process, 1) && ids.has(.group, 1) && ids.has(.session, 2)
        #expect(areMarks)
    }

    @Test func theLimitIsStocksAndTheLastNumberIsBelowIt() throws {
        let low = try ProcessIds<Int, Int>(limit: 10).limit
        let high = try ProcessIds<Int, Int>(limit: 1_000_000).limit
        #expect(low == 300 && high == 99999)
        var ids = try ProcessIds<Int, Int>()
        for number: Int32 in 0..<99998 { ids.mark(.process, number) }
        let last = try ids.reserve()
        #expect(last == 99998)
        #expect(throws: Errno.EAGAIN) { try ids.reserve() }
    }

    @Test func randompid() throws {
        var ids = try ProcessIds<Int, Int>(limit: 1000)
        ids.setRandomModulus(1, random: 1030)
        var modulus = ids.randomModulus
        #expect(modulus == 106)
        ids.setRandomModulus(5, random: 0)
        modulus = ids.randomModulus
        #expect(modulus == 100)
        ids.setRandomModulus(-3, random: 0)
        modulus = ids.randomModulus
        #expect(modulus == 900)
        ids.setRandomModulus(5000, random: 0)
        modulus = ids.randomModulus
        #expect(modulus == 900)
        ids.setRandomModulus(200, random: 0)
        let stepped = try ids.reserve(random: 250), next = try ids.reserve(random: 0)
        #expect(stepped == 51 && next == 52)
        // Past the limit it begins again from 2.
        for _ in 0..<5 { _ = try ids.reserve(random: 199) }
        let last = ids.last
        #expect(last < 1000)
        ids.setRandomModulus(0, random: 0)
        modulus = ids.randomModulus
        #expect(modulus == 0)
    }
}
