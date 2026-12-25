// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

@Suite struct UseTests {
    @Test func theLastIsNotGivenBackByItself() {
        let uses = UseCount()
        #expect(!uses.giveBackUnlessLast() && uses.value == 1)
        uses.add()
        #expect(uses.giveBackUnlessLast() && uses.value == 1)
        #expect(uses.giveBackUnlessLast() == false)
    }

    /// Somebody found the object between the look at the count and the object's lock.
    @Test func aNewUseSavesTheObject() {
        var spinning = Spinning()
        let uses = UseCount()
        #expect(uses.giveBackUnlessLast() == false)
        uses.add()
        #expect(!uses.giveBack(&spinning) && uses.value == 1)
        #expect(uses.giveBack(&spinning) && uses.value == 0)
        // From 0 again, as a vnode that is cached.
        uses.add()
        #expect(uses.value == 1)
    }

    @Test func tooManyLeak() {
        let uses = UseCount(startingAt: 1 << 31)
        uses.add()
        #expect(uses.giveBackUnlessLast() && uses.value >= 1 << 31)
    }

    private struct Thing: ~Copyable { var number: Int }

    @Test func aThreadLendsItsOwn() {
        let me = ThreadRef(16)
        let owned = ThreadOwned(Thing(number: 1))
        owned.adopt(by: me)
        for expected in 1...3 {
            let seen = owned.lend(to: me) { thing in
                defer { thing.number += 1 }
                return thing.number
            }
            #expect(seen == expected)
        }
        // An error passes, and the change before it stays.
        #expect(throws: Errno.EIO) {
            try owned.lend(to: me) { (thing) throws(Errno) in
                thing.number = 10
                throw .EIO
            }
        }
        #expect(owned.take(by: me).number == 10)
    }
}
