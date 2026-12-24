// SPDX-License-Identifier: BSD-2-Clause
// claim: Adding a written distance to an address is one add, and the test for overflow.
// asm[arm64,-Osize]: probe adds x0, x0, #0x1, lsl #12
// no-asm[-Osize]: probe call
import KernelFoundation
@c func probe(_ raw: UInt64) -> UInt64 { (Address<Physical>(raw) + 4096).rawValue }
