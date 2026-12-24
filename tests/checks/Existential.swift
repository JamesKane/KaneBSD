// SPDX-License-Identifier: BSD-2-Clause
protocol P { func f() -> Int }
struct A: P { let x: Int; func f() -> Int { x } }
struct B: P { let x: Int, y: Int, z: Int, w: Int; func f() -> Int { x &+ w } }
@inline(never) func pick(_ n: Int) -> any P { n > 3 ? A(x: n) : B(x: 1, y: n, z: 2, w: 3) }
@c public func use(_ n: Int) -> Int { pick(n).f() }
