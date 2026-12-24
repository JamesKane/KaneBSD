// SPDX-License-Identifier: BSD-2-Clause
// claim: A structure that holds a pointer needs `unsafe` for every field, a plain one too.
// expect: error [#StrictMemorySafety]
import ProbeC
func probe(_ value: inout with_pointer) { value.number = 1 }
