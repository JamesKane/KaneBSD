// SPDX-License-Identifier: BSD-2-Clause
// claim: Addresses of two spaces cannot be compared.
// expect: error binary operator '<' cannot be applied
import KernelFoundation
func wrong(_ a: Address<Physical>, _ b: Address<KernelVirtual>) -> Bool { a < b }
