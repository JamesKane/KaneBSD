// SPDX-License-Identifier: BSD-2-Clause
// claim: Synchronization has no Mutex on a freestanding target.
// expect: error cannot find 'Mutex' in scope
import Synchronization
let lock = Mutex<Int>(0)
