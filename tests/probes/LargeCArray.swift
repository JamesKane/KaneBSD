// SPDX-License-Identifier: BSD-2-Clause
// claim: A C array of more than 4096 elements does not import.
// expect: error has no member 'bytes'
import ProbeC
func small(_ value: fits) -> UInt8 { value.bytes.0 }
func large(_ value: too_large) -> UInt8 { value.bytes.0 }
