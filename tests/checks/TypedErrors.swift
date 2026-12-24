// SPDX-License-Identifier: BSD-2-Clause
enum Failure: Error { case code(Int32) }

/// What replaces a `rethrows` function: the error is generic, so nothing is boxed.
func withValue<R, E: Error>(_ value: Int32, _ body: (Int32) throws(E) -> R) throws(E) -> R {
    try body(value)
}

func use(_ value: Int32) throws(Failure) -> Int32 {
    // A closure that cannot throw may go to a `rethrows` function.
    let total = (0..<3).reduce(0) { $0 + $1 }
    let maybe: Int32? = value
    return try withValue(maybe ?? Int32(total)) { (v) throws(Failure) -> Int32 in
        if v < 0 { throw .code(v) }
        return v
    }
}
