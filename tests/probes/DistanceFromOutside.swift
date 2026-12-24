// SPDX-License-Identifier: BSD-2-Clause
// claim: The adding that traps takes only a number written in the source.
// expect: error cannot convert value of type 'UInt64' to expected argument type 'LiteralDistance'
import KernelFoundation
func wrong(_ address: Address<Physical>, _ distance: UInt64) -> Address<Physical> { address + distance }
