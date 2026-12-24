// SPDX-License-Identifier: BSD-2-Clause
// claim: A global that holds a lock directly is made at its first use, so the kernel has `Late`.
// asm[amd64,-Osize]: probe cmpxchg
// asm[arm64,-Osize]: probe clrex
// asm[riscv64,-Osize]: probe lr.d
import KernelFoundation
struct Table: ~Copyable { var count: UInt64 = 0 }
let table = SpinLock(Table())
@c func probe() -> UInt64 {
    var context = unsafe Sleepable()
    return table.withLock(&context) { table, _ in table.count &+= 1; return table.count }
}
