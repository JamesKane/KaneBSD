// SPDX-License-Identifier: BSD-2-Clause
// claim: A stored function is counted when it is called, even if it captures nothing. One that is `@convention(thin)`, which Swift does not document, is only an address. arch/Trap.swift depends on it.
// asm[-Osize]: callThick release
// no-asm: callThin swift_
struct Thick { let run: (inout Int) -> Void }
struct Thin { let run: @convention(thin) (inout Int) -> Void }
nonisolated(unsafe) var thick = Thick(run: { $0 += 1 })
nonisolated(unsafe) var thin = Thin(run: { $0 += 1 })
@c func setThick(_ other: Bool) { if other { thick = Thick(run: { $0 += 2 }) } }
@c func setThin(_ other: Bool) { if other { thin = Thin(run: { $0 += 2 }) } }
@c func callThick(_ value: Int) -> Int { var value = value; thick.run(&value); return value }
@c func callThin(_ value: Int) -> Int { var value = value; thin.run(&value); return value }
