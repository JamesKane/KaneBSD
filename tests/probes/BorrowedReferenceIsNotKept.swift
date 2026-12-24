// SPDX-License-Identifier: BSD-2-Clause
// claim: Keeping an object takes a reference of its own.
// expect: error is borrowed and cannot be consumed
import KernelFoundation
struct Object: Counted, ~Copyable { let references = RefCount() }
struct Holder: ~Copyable { let object: Ref<Object> }
func wrong(_ object: borrowing Ref<Object>) -> Holder { Holder(object: object) }
