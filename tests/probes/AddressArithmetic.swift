// SPDX-License-Identifier: BSD-2-Clause
// claim: Arithmetic on a generic Address<Space> compiles to one add.
// asm[arm64,-Osize]: probe add x0, x0, #0x1, lsl #12
// no-asm[-Osize]: probe call
enum Physical {}
struct Address<Space> {
    let raw: UInt64
    static func + (address: Self, offset: UInt64) -> Self { Self(raw: address.raw &+ offset) }
}
@c func probe(_ raw: UInt64) -> UInt64 { (Address<Physical>(raw: raw) + 4096).raw }
