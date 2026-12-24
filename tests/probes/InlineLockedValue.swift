// SPDX-License-Identifier: BSD-2-Clause
// claim: A plain value that is changed through a cast pointer to its borrowed owner is lost: no store, no warning.
// no-asm[arm64,-Osize]: probe str
// no-asm[riscv64,-Osize]: probe sd a
// no-asm[amd64,-Osize]: probe addq
import Synchronization
struct Naive: ~Copyable {
    let isTaken = Atomic<UInt32>(0)
    var value: UInt64
    borrowing func withLock(_ body: (inout UInt64) -> Void) {
        while isTaken.exchange(1, ordering: .acquiring) != 0 {}
        withUnsafePointer(to: value) { unsafe body(&UnsafeMutablePointer(mutating: $0).pointee) }
        isTaken.store(0, ordering: .releasing)
    }
}
struct Pair: ~Copyable { let lock: Naive }
let pair = Pair(lock: Naive(value: 7))
@c func probe(_ n: UInt64) { pair.lock.withLock { $0 &+= n } }
