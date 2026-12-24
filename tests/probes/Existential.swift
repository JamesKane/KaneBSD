// SPDX-License-Identifier: BSD-2-Clause
// claim: The compiler does not refuse `any P` under our flags, so our own checks have to.
protocol Device { func start() -> Int }
struct Disk: Device { let id: Int; func start() -> Int { id } }
@inline(never) func run(_ device: any Device) -> Int { device.start() }
@c func probe(_ id: Int) -> Int { run(Disk(id: id)) }
