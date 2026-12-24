// SPDX-License-Identifier: BSD-2-Clause
// claim: wrappingAdd on a word is one atomic instruction on RV64 and x86-64, and no loop.
// asm[riscv64,-Osize]: probe amoadd.d
// asm[amd64,-Osize]: probe lock
// no-asm[riscv64,-Osize]: probe lr.d
// no-asm[amd64,-Osize]: probe cmpxchg
import Synchronization
let counter = Atomic<UInt64>(0)
@c func probe() { counter.wrappingAdd(1, ordering: .relaxed) }
