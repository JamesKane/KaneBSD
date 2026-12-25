// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// One entry of a map in memory of its own: a node of its tree, a spare that waits to be
/// one, or a link of a list of entries that have left it.
struct Node<Entry: ~Copyable>: ~Copyable {
    /// The entry's pages.
    var first: UInt64 = 0
    var end: UInt64 = 0
    /// Of the whole subtree below and with this node: where its first entry begins, where its
    /// last one ends, and the largest gap between two of its entries.
    var lowest: UInt64 = 0
    var highest: UInt64 = 0
    var gap: UInt64 = 0
    var left = Link<Entry>.none
    /// In a list: the next one.
    var right = Link<Entry>.none
    var parent = Link<Entry>.none
    var height: UInt8 = 1
    /// Nil only in a spare.
    var entry: Entry?
}

/// Where a node is, or nowhere. All that is unsafe about the map is here. Only the map and
/// its lists hold links, and whoever owns a node frees it after it has unlinked it.
@safe struct Link<Entry: ~Copyable>: Equatable {
    private let pointer: UnsafeMutablePointer<Node<Entry>>?

    // Sound: no address at all.
    static var none: Link { unsafe Link(nil) }

    @unsafe private init(_ pointer: UnsafeMutablePointer<Node<Entry>>?) {
        // Sound: the caller's pointer is null or to a node.
        unsafe self.pointer = pointer
    }

    /// A new node with no entry. `ENOMEM` when there is no memory.
    static func make() throws(Errno) -> Link {
        // Sound: the memory is new, large enough for a node, and gets one at once.
        guard let place = unsafe allocate(Node<Entry>.self) else { throw .ENOMEM }
        unsafe place.initialize(to: Node())
        // Sound: it is to the node just made.
        return unsafe Link(place)
    }

    // Sound: only whether there is an address.
    var exists: Bool { unsafe pointer != nil }

    var node: Node<Entry> {
        // Sound: a link that exists is to a live node, by the type's rule.
        unsafeAddress { unsafe UnsafePointer(pointer.unsafelyUnwrapped) }
        // Sound: as above. The map that holds the node is held exclusively by whoever changes it.
        nonmutating unsafeMutableAddress { unsafe pointer.unsafelyUnwrapped }
    }

    /// Ends the node, and its entry if it has one.
    func free() {
        // Sound: the caller owns the node, has unlinked it, and does not use the link again.
        unsafe destroy(pointer.unsafelyUnwrapped)
    }

    static func == (one: Link, other: Link) -> Bool {
        // Sound: only the addresses are compared.
        unsafe one.pointer == other.pointer
    }
}
