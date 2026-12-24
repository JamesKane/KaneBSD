// SPDX-License-Identifier: BSD-2-Clause
@inline(never) func len(_ a: String) -> Int { a.utf8.count }
@c public func use(_ n: Int) -> Int { len(n > 3 ? "a long string that is not small at all" : "b") }
