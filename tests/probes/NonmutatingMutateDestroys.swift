// SPDX-License-Identifier: BSD-2-Clause
// claim: To change a field through a `nonmutating mutate` accessor destroys the whole value. Addressors do not.
// asm[amd64,-Osize]: probe $0x63
// asm[arm64,-Osize]: probe #0x63
// no-asm[amd64,-Osize]: right $0x63
// no-asm[arm64,-Osize]: right #0x63
import ProbeC
struct Guard: ~Copyable {
    let id: Int32
    deinit { event(99) }
}
struct Node: ~Copyable {
    var number: Int32
    let held: Guard
}
@unsafe struct Link {
    let pointer: UnsafeMutablePointer<Node>
    var node: Node {
        @_unsafeSelfDependentResult borrow { unsafe pointer.pointee }
        @_unsafeSelfDependentResult nonmutating mutate { unsafe &pointer.pointee }
    }
    var other: Node {
        unsafeAddress { unsafe UnsafePointer(pointer) }
        nonmutating unsafeMutableAddress { unsafe pointer }
    }
}
@c func probe(_ place: UnsafeMutableRawPointer) {
    unsafe Link(pointer: place.assumingMemoryBound(to: Node.self)).node.number = 5
}
@c func right(_ place: UnsafeMutableRawPointer) {
    unsafe Link(pointer: place.assumingMemoryBound(to: Node.self)).other.number = 5
}
