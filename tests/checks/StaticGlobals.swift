// SPDX-License-Identifier: BSD-2-Clause
import Synchronization

let count = Atomic<Int>(4)
let table: InlineArray<4, UInt64> = [1, 2, 3, 4]
@c public func use(_ index: Int) -> UInt64 { UInt64(count.load(ordering: .relaxed)) &+ table[index] }
