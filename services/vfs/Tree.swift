// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The steps of a walk and of a removal that lock vnodes (docs/lld/vnode-layer.md, Along a
// path), written against a world, so that the model checker runs them. The kernel's world is
// `VnodeTree`.
//
// The order: a directory before what is in it. Nobody who holds a vnode asks for its parent,
// or for itself, by number.

/// Which of the names that an operation has in hand, or `..`.
enum NameSlot: Equatable, Sendable { case first, second, parent }

/// What is removed: stock's `unlink` or `rmdir`.
enum RemoveKind: Equatable, Sendable { case file, directory }

/// What the steps run on. The steps that have a default here are requirements too, so that a
/// model can plant a bug in one.
protocol TreeWorld: ~Copyable {
    /// One use of a vnode.
    associatedtype Node: ~Copyable
    /// A vnode that is locked. It cannot be kept.
    associatedtype Locked: ~Copyable, ~Escapable
    /// Where `find` leaves the places of the names, for the change.
    associatedtype Places: ~Copyable

    /// The number of a file. It never changes in a use's life.
    borrowing func number(of node: borrowing Node) -> UInt64
    borrowing func isDirectory(_ node: borrowing Node) -> Bool
    /// The number of the root directory of the mount of `node`.
    borrowing func rootNumber(of node: borrowing Node) -> UInt64
    borrowing func share(_ node: borrowing Node) -> Node
    borrowing func end(_ node: consuming Node, _ context: inout Sleepable)
    /// The vnode of a number in the mount of `near`, which may wait for one that is reclaimed.
    borrowing func vnode(_ id: UInt64, near: borrowing Node, _ context: inout Sleepable) throws(Refusal) -> Node

    borrowing func withShared<R: ~Copyable>(
        _ node: borrowing Node, _ context: inout Sleepable,
        _ body: (borrowing Locked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R
    borrowing func withExclusive<R: ~Copyable>(
        _ node: borrowing Node, _ context: inout Sleepable,
        _ body: (inout Locked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R
    /// Two that are no directories, locked exclusively in the order that all have for them.
    borrowing func withFiles<R: ~Copyable>(
        _ first: borrowing Node, _ second: borrowing Node, _ context: inout Sleepable,
        _ body: (inout Locked, inout Locked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R
    /// The mount's lock for renames between directories.
    borrowing func withRenames<R: ~Copyable>(
        of node: borrowing Node, _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R

    /// Permission to search, for `.`.
    borrowing func search(_ directory: borrowing Locked, _ context: inout Sleepable) throws(Refusal)
    /// The number of a name, with permission to search. `ENOENT`. `isOurs`: the layer looks
    /// for itself, and asks nobody.
    borrowing func lookup(
        _ slot: NameSlot, in directory: borrowing Locked, isOurs: Bool, _ context: inout Sleepable
    ) throws(Refusal) -> UInt64
    /// The number that a name has, or nil, under the exclusive lock, for a change. The place
    /// goes into `places`.
    borrowing func find(
        _ slot: NameSlot, for purpose: Purpose, in directory: inout Locked, _ places: inout Places,
        _ context: inout Sleepable
    ) throws(Refusal) -> UInt64?
    /// Whether names may be taken out of this directory, or put into it: `EROFS`, `EACCES`.
    borrowing func mayChange(_ directory: borrowing Locked, _ context: inout Sleepable) throws(Refusal)
    borrowing func settle(_ directory: inout Locked, _ context: inout Sleepable)

    /// With both locked: whether this name may go.
    borrowing func mayRemove(
        _ kind: RemoveKind, _ directory: borrowing Locked, _ file: borrowing Locked, _ context: inout Sleepable
    ) throws(Refusal)
    borrowing func remove(
        _ kind: RemoveKind, _ directory: inout Locked, _ file: inout Locked, _ places: inout Places,
        _ context: inout Sleepable
    ) throws(Refusal)

    // Steps that a model may plant a bug in.
    borrowing func itself(_ directory: borrowing Node, _ context: inout Sleepable) throws(Refusal) -> Node
    borrowing func parent(of directory: borrowing Node, isOurs: Bool, _ context: inout Sleepable)
        throws(Refusal) -> Node
}

extension TreeWorld where Self: ~Copyable {
    borrowing func itself(_ directory: borrowing Node, _ context: inout Sleepable) throws(Refusal) -> Node {
        try kernelItself(directory, &context)
    }
    borrowing func parent(of directory: borrowing Node, isOurs: Bool, _ context: inout Sleepable)
        throws(Refusal) -> Node {
        try kernelParent(of: directory, isOurs: isOurs, &context)
    }

    /// `.`: the walk has the vnode, and does not ask for it.
    borrowing func kernelItself(_ directory: borrowing Node, _ context: inout Sleepable) throws(Refusal) -> Node {
        try withShared(directory, &context) { (locked, context) throws(Refusal) in try search(locked, &context) }
        return share(directory)
    }

    /// A name that is neither `.` nor `..`: the file cannot go between the lookup and the
    /// use, since the directory is locked.
    borrowing func child(of directory: borrowing Node, _ slot: NameSlot, _ context: inout Sleepable)
        throws(Refusal) -> Node {
        try withShared(directory, &context) { (locked, context) throws(Refusal) -> Node in
            let id = try lookup(slot, in: locked, isOurs: false, &context)
            return try vnode(id, near: directory, &context)
        }
    }

    private borrowing func parentNumber(of directory: borrowing Node, isOurs: Bool, _ context: inout Sleepable)
        throws(Refusal) -> UInt64 {
        try withShared(directory, &context) { (locked, context) throws(Refusal) in
            try lookup(.parent, in: locked, isOurs: isOurs, &context)
        }
    }

    /// `..`: the number, then the lock of the child is let go, and only then the vnode of the
    /// number is asked for. Then whether the child still names it, and else once more.
    borrowing func kernelParent(of directory: borrowing Node, isOurs: Bool, _ context: inout Sleepable)
        throws(Refusal) -> Node {
        while true {
            let id = try parentNumber(of: directory, isOurs: isOurs, &context)
            // A directory that is its own parent and is not the root has nothing above it.
            if id == number(of: directory) { return share(directory) }
            var found: Node? = nil
            var failure: Refusal? = nil
            do throws(Refusal) {
                found = try vnode(id, near: directory, &context)
            } catch {
                failure = error
            }
            let again: UInt64
            do throws(Refusal) {
                again = try parentNumber(of: directory, isOurs: isOurs, &context)
            } catch {
                if let node = found.take() { end(node, &context) }
                throw error
            }
            if again == id {
                if let node = found.take() { return node }
                throw failure!
            }
            if let node = found.take() { end(node, &context) }
        }
    }

    /// `unlink` and `rmdir`, in the write section: the directory, the name in it, and then
    /// the file, which is under it. The file's use goes into `kept`, for the caller to end
    /// outside the write section: its `lastUse` is then done at once.
    borrowing func removeName(
        _ kind: RemoveKind, from directory: borrowing Node, expecting: UInt64? = nil, _ places: inout Places,
        _ kept: inout Node?,
        _ context: inout Sleepable
    ) throws(Refusal) {
        try withExclusive(directory, &context) { (locked, context) throws(Refusal) in
            guard let id = try find(.first, for: .remove, in: &locked, &places, &context) else { throw .errno(.ENOENT) }
            try mayChange(locked, &context)
            kept = try vnode(id, near: directory, &context)
            switch kept {
            case .some(let node):
                try withExclusive(node, &context) { (file, context) throws(Refusal) in
                    try mayRemove(kind, locked, file, &context)
                    if let expecting, expecting != id { throw .errno(.EDEADLK) }
                    try remove(kind, &locked, &file, &places, &context)
                }
            case .none: break
            }
            settle(&locked, &context)
        }
    }
}
