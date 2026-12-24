// SPDX-License-Identifier: BSD-2-Clause
// claim: A counted reference cannot be used after it was given away.
// expect: error used after consume
import KernelFoundation
struct Object: Counted, ~Copyable { let references = RefCount(); let id = 1 }
func wrong(_ first: consuming Ref<Object>) -> Int { let second = first; return first.object.id + second.object.id }
