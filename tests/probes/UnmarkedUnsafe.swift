// SPDX-License-Identifier: BSD-2-Clause
// claim: An unsafe operation without `unsafe` in front of it is an error under our flags.
// expect: error [#StrictMemorySafety]
@c func probe(_ pointer: UnsafePointer<Int>) -> Int { pointer.pointee }
