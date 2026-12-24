// SPDX-License-Identifier: BSD-2-Clause
// claim: A token passed `borrowing` can be used inside a closure that must not have it. So contexts are `inout`.
// expect: compiles
struct Token: ~Copyable {}
func sleep(_ token: borrowing Token) {}
func locked(_ token: borrowing Token, _ body: () -> Void) { body() }
func wrong(_ token: borrowing Token) { locked(token) { sleep(token) } }
