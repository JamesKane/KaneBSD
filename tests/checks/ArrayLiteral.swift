// SPDX-License-Identifier: BSD-2-Clause
@inline(never) func sum(_ a: [Int]) -> Int { var s = 0; for x in a { s &+= x }; return s }
@c public func use(_ n: Int) -> Int { sum([n, 2, 3]) }
