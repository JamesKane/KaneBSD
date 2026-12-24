// SPDX-License-Identifier: BSD-2-Clause
// claim: A throws(E) closure passed to a `rethrows` function is accepted silently, and the error arrives corrupt. With some error types, this one included, the compiler crashes at -Onone instead. cmake/CheckBoxedErrors.cmake refuses the pattern.
// expect[-Onone]: crash
enum Failure: Error { case code(Int32), other }
@inline(never) func call<R>(_ body: (Int) throws -> R) rethrows -> R { try body(1) }

@c func probe(_ n: Int32) -> Int32 {
    do {
        return try call { (_) throws(Failure) -> Int32 in
            if n > 0 { throw .code(n) }
            return 0
        }
    } catch { return -1 }
}
