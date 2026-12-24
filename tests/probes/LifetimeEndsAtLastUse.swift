// SPDX-License-Identifier: BSD-2-Clause
// claim: A ~Copyable value is destroyed after its last use, not at the end of its scope. `_ = consume` keeps it.
// asm[arm64,-Osize]: early mov w0, #0x63
// asm[arm64,-Osize]: early b 0x
import ProbeC
struct Guard: ~Copyable {
    let id: Int32
    deinit { event(99) }
}
@c func early() { let guardValue = Guard(id: 1); event(guardValue.id); event(3) }
@c func kept() { let guardValue = Guard(id: 1); event(3); _ = consume guardValue }
