// SPDX-License-Identifier: BSD-2-Clause
// claim: Making a context is an unsafe act, so layers without unsafe code cannot.
// expect: error [#StrictMemorySafety]
import KernelFoundation
func wrong() { var context = Sleepable(); _ = consume context }
