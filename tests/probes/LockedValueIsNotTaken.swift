// SPDX-License-Identifier: BSD-2-Clause
// claim: A locked value cannot be moved out of its lock.
// expect: error missing reinitialization of inout parameter 'table' after consume
import KernelFoundation
struct Table: ~Copyable { var count = 0 }
func wrong(_ lock: borrowing SpinLock<Table>, _ context: inout Sleepable) -> Table { lock.withLock(&context) { table, _ in table } }
