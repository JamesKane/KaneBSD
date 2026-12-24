// SPDX-License-Identifier: BSD-2-Clause
// claim: A `static inline` C accessor is inlined into Swift. This depends on the flags: -ffreestanding stops it.
// asm[arm64,-Osize]: probe ldr w8, [x0]
// no-asm[-Osize]: probe mmio_read32
import ProbeC
@c func probe(_ address: UInt) -> UInt32 { mmio_read32(address) &* 3 }
