// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import KernelFoundation
import Synchronization

// What an object is behind its functions: of any type, there from its first use to its last
// (docs/lld/vnode-layer.md, Open files). An open file is such an object.

/// The body of one object.
public struct Body: ~Copyable {
    /// From `Erased.leak`, or 0 once it was taken.
    fileprivate let address: Atomic<UInt>

    public init(_ body: consuming Erased) { address = Atomic(body.leak()) }

    deinit {
        let address = address.load(ordering: .relaxed)
        // Sound: from `leak`, and nobody has it any more.
        if address != 0 { _ = unsafe Erased(adopting: address) }
    }
}

/// An object with a body. Once its last use has gone, it gets no other.
public protocol Bodied: Used, ~Copyable {
    var body: Body { borrow }
}

extension Use where Object: Bodied & ~Copyable {
    /// A panic if the body is of another type.
    public subscript<Value: ~Copyable>(bodyAs _: Value.Type) -> Value {
        // Sound: the body is taken only when there is no use, and this is one.
        @_unsafeSelfDependentResult borrow { unsafe Erased.place(of: Value.self, at: object.body.address.load(ordering: .relaxed)).pointee }
    }
}

extension Ref where Object: Bodied & ~Copyable {
    /// For `giveBackLast`, once the last use has gone. A panic before that, or a second time.
    public borrowing func takeBody() -> Erased {
        precondition(object.uses.value == 0, "a body is taken from an object in use")
        let address = object.body.address.exchange(0, ordering: .relaxed)
        precondition(address != 0, "a body is taken twice")
        // Sound: from `leak`, and taken out for good.
        return unsafe Erased(adopting: address)
    }
}
#endif
