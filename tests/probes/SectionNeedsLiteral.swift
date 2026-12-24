// SPDX-License-Identifier: BSD-2-Clause
// claim: @section does not accept InlineArray(repeating:), so a zeroed stack cannot be placed from Swift.
// expect: error not supported in a literal expression
@section(".bss.stacks") nonisolated(unsafe) var stack = InlineArray<16384, UInt8>(repeating: 0)
