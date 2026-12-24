// SPDX-License-Identifier: BSD-2-Clause
enum Failure: Error { case code(Int32) }

func sum(_ limit: Int32) throws(Failure) -> Int32 {
    do {
        return try (0..<3).reduce(Int32(0)) { (total, next) throws(Failure) -> Int32 in
            if next > limit { throw .code(limit) }
            return total + Int32(next)
        }
    } catch { throw .code(-1) }
}
