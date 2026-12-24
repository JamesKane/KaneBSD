// SPDX-License-Identifier: BSD-2-Clause
struct M { let f: (Int) -> Int }
@inline(never) func make(_ n: Int) -> M { M(f: { $0 + n }) }
@c public func use(_ n: Int) -> Int { make(n).f(1) }
