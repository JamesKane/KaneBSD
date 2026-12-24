// SPDX-License-Identifier: BSD-2-Clause
// claim: A large zeroed global is static at -Osize, and initialised lazily through swift_once at -Onone.
// asm[-Onone]: $e11LargeGlobal5tables11InlineArrayVy$4095_s6UInt64VGvau swift_once
// no-asm[-Osize]: probe swift_once
nonisolated(unsafe) var table = InlineArray<4096, UInt64>(repeating: 0)
@c func probe(_ index: Int) -> UInt64 { table[index] }
