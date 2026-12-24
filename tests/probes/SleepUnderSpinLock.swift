// SPDX-License-Identifier: BSD-2-Clause
// claim: Code inside a spin lock cannot use the context that the lock was taken with.
// expect: error overlapping accesses to 'context'
import KernelFoundation
func sleep(_ context: inout Sleepable) {}
func wrong(_ lock: borrowing SpinLock<Int>, _ context: inout Sleepable) {
    lock.withLock(&context) { _, _ in sleep(&context) }
}
