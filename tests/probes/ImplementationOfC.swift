// SPDX-License-Identifier: BSD-2-Clause
// claim: Swift can implement a function that a C header declares, under its C name.
// symbol: implemented_in_swift
import ProbeC
@c @implementation public func implemented_in_swift(_ value: Int32) -> Int32 { value &+ 1 }
