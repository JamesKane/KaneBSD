// SPDX-License-Identifier: BSD-2-Clause
// claim: RawSpan cannot load a struct of ours: ConvertibleFromBytes is closed to code outside the standard library.
// expect: error must be defined in the standard library module
struct Header { var magic: UInt32; var length: UInt32 }
extension Header: ConvertibleFromBytes {}
