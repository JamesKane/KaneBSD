// SPDX-License-Identifier: BSD-2-Clause
// claim: What a spin lock lends is not a context that may sleep.
// expect: error cannot convert value of type 'Spinning' to expected argument type 'Sleepable'
import KernelFoundation
func sleep(_ context: inout Sleepable) {}
func wrong(_ lock: borrowing SpinLock<Int>, _ context: inout Sleepable) {
    lock.withLock(&context) { _, spinning in sleep(&spinning) }
}
