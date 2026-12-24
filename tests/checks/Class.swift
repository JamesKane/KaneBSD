// SPDX-License-Identifier: BSD-2-Clause
final class Box { var n: Int; init(_ n: Int) { self.n = n } }
nonisolated(unsafe) var kept: Box? = nil
@c public func use(_ n: Int) -> Int { let b = Box(n); unsafe kept = b; return b.n }
