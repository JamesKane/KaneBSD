// SPDX-License-Identifier: BSD-2-Clause
// claim: A `Late` global is plain data, and is not made at its first use.
// no-asm[amd64,-Osize]: probe cmpxchg
// no-asm[arm64,-Osize]: probe clrex
// no-asm[riscv64,-Osize]: probe lr.d
import KernelFoundation
struct Table: ~Copyable { var count: UInt64 = 0 }
let table = Late<SpinLock<Table>>()
@c func probe() -> UInt64 {
    var context = unsafe Sleepable()
    return table.value.withLock(&context) { table, _ in table.count &+= 1; return table.count }
}
