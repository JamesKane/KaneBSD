// SPDX-License-Identifier: BSD-2-Clause
enum Failure: Error { case code(Int32) }

func check(_ value: Int32) throws -> Int32 {
    if value < 0 { throw Failure.code(value) }
    return value
}
