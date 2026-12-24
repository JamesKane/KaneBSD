// SPDX-License-Identifier: BSD-2-Clause
// claim: A structure declared `safe` still needs `unsafe` for a field that is a pointer.
// expect: error [#StrictMemorySafety]
import ProbeC
func probe(_ value: inout declared_safe) { value.pointer = nil }
