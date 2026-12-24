// SPDX-License-Identifier: BSD-2-Clause
// claim: Nor through a function that takes the lock for it.
// expect: error overlapping accesses to 'context'
import KernelFoundation
func sleep(_ context: inout Sleepable) {}
func helper(_ lock: borrowing SpinLock<Int>, _ context: inout Sleepable, _ body: () -> Void) {
    lock.withLock(&context) { _, _ in body() }
}
func wrong(_ lock: borrowing SpinLock<Int>, _ context: inout Sleepable) { helper(lock, &context) { sleep(&context) } }
