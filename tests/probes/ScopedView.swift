// SPDX-License-Identifier: BSD-2-Clause
// claim: A ~Escapable view tied to its owner cannot outlive it.
// expect: error lifetime-dependent value escapes its scope
struct Owner: ~Copyable { var value = 1 }
struct View: ~Copyable, ~Escapable {
    let value: Int
    @_lifetime(borrow owner) init(_ owner: borrowing Owner) { value = owner.value }
}
@_lifetime(immortal) func leak() -> View { let owner = Owner(); return View(owner) }
