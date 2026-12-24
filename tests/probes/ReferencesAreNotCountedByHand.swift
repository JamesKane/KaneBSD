// SPDX-License-Identifier: BSD-2-Clause
// claim: Only Ref counts.
// expect: error 'release' is inaccessible
import KernelFoundation
struct Object: Counted, ~Copyable { let references = RefCount() }
func wrong(_ object: borrowing Ref<Object>) { _ = object.object.references.release() }
