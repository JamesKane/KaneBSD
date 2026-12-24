// SPDX-License-Identifier: BSD-2-Clause
// claim: Retain does nothing to an object at an address with bit 63 set, which is every kernel address. When this fails, charter D5 can be looked at again.
// asm[amd64,-Osize]: swift_retain jle
// asm[arm64,-Osize]: swift_retain b.lt
final class Object { var value: Int; init(_ value: Int) { self.value = value } }
nonisolated(unsafe) var shared: Object?
@c func set(_ value: Int) { shared = Object(value) }
@c func get() -> Int { shared?.value ?? 0 }
