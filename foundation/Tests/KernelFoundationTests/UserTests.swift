// SPDX-License-Identifier: BSD-2-Clause
@testable import KernelFoundation
import Testing

@Suite struct UserTests {
    @Test(arguments: [UserHalf.amd64, .arm64, .riscv64]) func aRangeEndsInTheUserHalf(_ half: UserHalf) {
        #expect(half.contains(0, count: 1))
        #expect(half.contains(half.end - 1, count: 1))
        #expect(half.contains(half.end - 4096, count: 4096))
        #expect(!half.contains(half.end - 4096, count: 4097))
        #expect(!half.contains(half.end, count: 1))
        #expect(!half.contains(.max, count: 1), "the sum overflows")
        #expect(!half.contains(.max - 10, count: .max))
        #expect(!half.contains(0, count: -1))
    }

    /// As stock's `copyin`: amd64 looks at the address first, and the others at the count.
    @Test func anEmptyRange() {
        #expect(UserHalf.amd64.contains(UserHalf.amd64.end, count: 0))
        #expect(!UserHalf.amd64.contains(.max, count: 0))
        #expect(UserHalf.arm64.contains(.max, count: 0))
        #expect(UserHalf.riscv64.contains(.max, count: 0))
    }

    @Test func aBadRangeIsEFAULT() throws {
        #expect(throws: Errno.EFAULT) { try UserRange(.max, count: 2) }
        let range = try UserRange(4096, count: 10)
        #expect(range.start == 4096 && range.count == 10)
    }
}
