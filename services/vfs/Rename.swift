// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// `rename` (docs/lld/vnode-layer.md, Along a path, Rename). The steps that lock are in
// TreeRename.swift. The errors are those of FreeBSD's `kern_renameat` and `ufs_rename`.

public struct RenameOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `AT_RENAME_NOREPLACE`
    public static var noReplace: RenameOptions { RenameOptions(rawValue: 1) }
    /// `ENOTCAPABLE` for a directory, which stock does not move for a walk that was to stay
    /// beneath its start.
    public static var filesOnly: RenameOptions { RenameOptions(rawValue: 2) }
}

/// What the source is, before the target's path is walked: so that its errors come first, and
/// the target's path is judged by its kind. True for a directory.
private func lookAtSource(
    _ tree: borrowing VnodeTree, _ directory: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Refusal) -> Bool {
    var found: Use<Vnode>? = nil
    try tree.withShared(directory, &context) { (locked, context) throws(Refusal) in
        let id = try tree.lookup(.first, in: locked, isOurs: false, &context)
        try tree.mayChange(locked, &context)
        found = try tree.vnode(id, near: directory, &context)
    }
    let file = found.take()!
    let isDirectory = file.object.kind == .directory
    file.end(&context)
    if tree.firstHasSlash && !isDirectory { throw .errno(.ENOTDIR) }
    return isDirectory
}

@inline(never) private func settle(
    _ tree: borrowing VnodeTree, _ directory: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Refusal) {
    try tree.withExclusive(directory, &context) { (locked, context) throws(Refusal) in tree.settle(&locked, &context) }
}

/// Both paths are walked: the write section, and the steps.
@inline(never) private func renameIn(
    _ tree: borrowing VnodeTree, _ from: borrowing Use<Vnode>, _ to: borrowing Use<Vnode>,
    _ context: inout Sleepable
) throws(Refusal) {
    var kept = RenameUses<Use<Vnode>>()
    var places = VnodePlaces()
    var outcome = RenameOutcome.done
    var failure: Refusal? = nil
    let isOneDirectory = tree.number(of: from) == tree.number(of: to)
    do throws(Refusal) {
        try from.object.mount.object.changing(&context) { (context) throws(Refusal) in
            if isOneDirectory {
                try tree.renameWithin(from, &places, &kept, &context)
            } else {
                outcome = try tree.renameBetween(from, to, &places, &kept, &context)
            }
            if outcome == .again { return }
            // Each with only itself locked.
            try settle(tree, to, &context)
            if !isOneDirectory { try settle(tree, from, &context) }
        }
    } catch {
        failure = error
    }
    // Outside the write section, so that a file without a name goes now.
    kept.source.take()?.end(&context)
    kept.target.take()?.end(&context)
    kept.seen.take()?.end(&context)
    if let failure { throw failure }
    // The names are not what they were: begin again at the paths.
    if outcome == .again { throw .lookAgain(first: nil) }
}

/// Walks to the directory of one of the two names, which goes into `tree` at `slot`. Each
/// walk ends before the next: a walker is large for a kernel stack.
@inline(never) private func walkToName(
    _ descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ slot: NameSlot, _ tree: inout VnodeTree,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Refusal) -> Use<Vnode> {
    try withWalk(descriptor, path, .none, caller, .rename, &context) { (walker, walked, _) throws(Refusal) in
        if slot == .first {
            tree.names[0] = walker.tree.names[0]
            tree.firstHasSlash = walker.tree.firstHasSlash
        } else {
            tree.names[1] = walker.tree.names[0]
            tree.secondHasSlash = walker.tree.firstHasSlash
        }
        // A walk for a rename ends in a name or not at all.
        return walked.directory()
    }
}

@inline(never) private func renameOnce(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, to targetDescriptor: borrowing Use<Vnode>?,
    _ targetPath: RawSpan, _ options: RenameOptions, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Refusal) {
    var tree = try makeTree(caller.credential.share())
    tree.keepsTarget = options.contains(.noReplace)
    let from = try walkToName(descriptor, path, .first, &tree, caller, &context)
    var isSourceDirectory = false
    do throws(Refusal) {
        isSourceDirectory = try lookAtSource(tree, from, &context)
    } catch {
        from.object.mount.object.prepareRetry(error, &context)
        from.end(&context)
        throw error
    }
    let to: Use<Vnode>
    do throws(Refusal) {
        to = try walkToName(targetDescriptor, targetPath, .second, &tree, caller, &context)
    } catch {
        from.end(&context)
        // Stock's answer for `/` as the target of a directory.
        if isSourceDirectory && error == .errno(.EISDIR) && isRoot(targetPath) { throw .errno(.EINVAL) }
        throw error
    }
    do throws(Refusal) {
        if from.object.mount.address != to.object.mount.address { throw .errno(.EXDEV) }
        if isSourceDirectory && options.contains(.filesOnly) { throw .errno(.ENOTCAPABLE) }
        try renameIn(tree, from, to, &context)
    } catch {
        to.end(&context)
        from.end(&context)
        throw error
    }
    to.end(&context)
    from.end(&context)
}

/// `rename`, and with options `renameat2`.
public func rename(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, to targetDescriptor: borrowing Use<Vnode>?,
    _ targetPath: RawSpan, _ options: RenameOptions = .none, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) {
    try retrying(&context) { (context) throws(Refusal) in
        try renameOnce(from: descriptor, path, to: targetDescriptor, targetPath, options, caller, &context)
    }
}

private func isRoot(_ path: RawSpan) -> Bool {
    for index in 0..<path.byteCount where path.byte(index) != 0x2f { return false }
    return path.byteCount != 0
}
