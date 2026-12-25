// SPDX-License-Identifier: BSD-2-Clause
// claim: While a guarded value is lent, its lock's guard cannot reach it a second time.
// expect: error overlapping accesses to 'gate'
import KernelFoundation
struct Gate: CellGuard, ~Copyable { let cellKey: UInt64 = 1 }
func wrong(_ cell: borrowing GuardedCell<Int, Gate>, _ gate: inout Gate) {
    cell.withValue(&gate) { value in cell.withValue(&gate) { $0 = value } }
}
