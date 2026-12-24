// SPDX-License-Identifier: BSD-2-Clause
// claim: A context cannot be kept for later.
// expect: error missing reinitialization of inout parameter 'context' after consume
import KernelFoundation
struct Keeper: ~Copyable { var context: Sleepable }
func wrong(_ context: inout Sleepable) -> Keeper { Keeper(context: context) }
