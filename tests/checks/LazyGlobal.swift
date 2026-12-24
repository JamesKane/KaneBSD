// SPDX-License-Identifier: BSD-2-Clause
import Synchronization

let starts = Atomic<Int>(0)
/// Known only when it runs.
func next() -> Int { starts.wrappingAdd(1, ordering: .relaxed).newValue }

let first = next()
@c public func use() -> Int { first }
