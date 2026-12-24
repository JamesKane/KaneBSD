// SPDX-License-Identifier: BSD-2-Clause
// claim: A structure declared `safe` before its definition needs no `unsafe` for a plain field.
// expect: compiles
import ProbeC
func probe(_ value: inout declared_safe) { value.number = 1 }
