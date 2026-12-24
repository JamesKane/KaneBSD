// SPDX-License-Identifier: BSD-2-Clause
// claim: A macro holding a plain number imports. One holding a cast, as ioctl numbers do, does not.
// expect: error cannot find 'CAST_NUMBER' in scope
import ProbeC
let plain = PLAIN_NUMBER
let cast = CAST_NUMBER
