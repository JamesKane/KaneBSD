// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Maps
import Vfs

// `rename`, with all its vnodes locked. The layer has seen to loops, kinds and mounts, and
// to two names of one file. What is refused is refused before anything changes, and after
// that nothing can fail: the entry moves with its own memory.

extension TmpFs {
    static func rename(_ nodes: inout RenameSet, _ from: Name, at source: consuming Place, _ to: Name,
                              at target: consuming Place, _ context: inout Sleepable) throws(Refusal) {
        let above = nodes.with(TmpFs.self, .fromDirectory) { $0.node.file.share() }
        let into = nodes.with(TmpFs.self, .toDirectory) { $0.node.file.share() }
        let node = nodes.with(TmpFs.self, .source) { $0.node.file.share() }
        var replaced: Ref<TmpNode>? = nil
        if nodes.hasTarget { replaced = nodes.with(TmpFs.self, .target) { $0.node.file.share() } }
        let deepest = nodes.with(TmpFs.self, .fromDirectory) { $0.volume.measuresStack }
        try mayRename(above.object, into.object, node.object, replaced)
        let depth = move(
            above.object, into.object, node.object, source.first, hasTarget: nodes.hasTarget, target.first, to)
        relink(above.object, into.object, node.object, replaced)
        if deepest {
            nodes.with(TmpFs.self, .fromDirectory) { directory in
                directory.volume.withTotals { $0.deepest = max($0.deepest, depth) }
            }
        }
    }

    /// Stock's checks, in its order.
    @inline(never) private static func mayRename(
        _ above: borrowing TmpNode, _ into: borrowing TmpNode, _ node: borrowing TmpNode,
        _ replaced: borrowing Ref<TmpNode>?
    ) throws(Refusal) {
        // A removed directory takes no name.
        try mayEnter(into)
        let target = into.attributes
        switch replaced {
        case .some(let replaced):
            if replaced.object.attributes.keepsItsName || target.isAppendOnly { throw .errno(.EPERM) }
            if replaced.object.kind == .directory && replaced.object.withState({ $0.directory.count }) != 0 {
                throw .errno(.ENOTEMPTY)
            }
        case .none: break
        }
        let source = above.attributes
        if node.attributes.keepsItsName || source.isAppendOnly || source.isImmutable { throw .errno(.EPERM) }
    }

    /// The entries: the source's leaves its directory, the target's goes, and the source's
    /// comes under its new name. Returns how deep in the stack this was.
    @inline(never) private static func move(
        _ above: borrowing TmpNode, _ into: borrowing TmpNode, _ node: borrowing TmpNode, _ sourceCookie: UInt64,
        hasTarget: Bool, _ targetCookie: UInt64, _ to: borrowing Name
    ) -> Int {
        var moving = RemovedEntries<Dirent>(), gone = RemovedEntries<Dirent>()
        leave(above, sourceCookie, node.kind, into: &moving)
        if hasTarget { leave(into, targetCookie, node.kind, into: &gone) }
        return insert(into, &moving, to, isDirectory: node.kind == .directory)
    }

    /// The source's entry, under its new name.
    @inline(never) private static func insert(
        _ into: borrowing TmpNode, _ moving: inout RemovedEntries<Dirent>, _ to: borrowing Name, isDirectory: Bool
    ) -> Int {
        var depth = 0
        let name = to.bytes
        into.withState { state in
            guard state.directory.insert(renaming: &moving, to: name) else { panic("tmpfs: a rename of nothing") }
            state.attributes.touchModified()
            if isDirectory { state.attributes.links += 1 }
            depth = stackBytesInUse()
        }
        return depth
    }

    /// What the files are now.
    @inline(never) private static func relink(
        _ above: borrowing TmpNode, _ into: borrowing TmpNode, _ node: borrowing TmpNode,
        _ replaced: borrowing Ref<TmpNode>?
    ) {
        let parent = node.kind == .directory ? into.id : 0
        node.change {
            $0.parent = parent
            $0.touchChanged()
        }
        switch replaced {
        case .some(let replaced):
            let isDirectory = replaced.object.kind == .directory
            replaced.object.change {
                $0.links = isDirectory ? 0 : $0.links - 1
                if isDirectory { $0.parent = 0 }
                $0.touchChanged()
            }
        case .none: break
        }
    }
}
