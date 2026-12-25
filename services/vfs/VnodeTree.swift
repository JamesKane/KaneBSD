// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// The kernel's world for the steps of Tree.swift and TreeRename.swift: vnodes, their locks,
// and the checks, with FreeBSD's errors.

/// The places of the names that a change has looked up.
struct VnodePlaces: ~Copyable {
    var first: Place? = nil
    var second: Place? = nil
}

struct VnodeTree: RenameWorld, ~Copyable {
    typealias Node = Use<Vnode>
    typealias Locked = LockedVnode
    typealias Places = VnodePlaces

    let credential: Ref<Credential>
    /// The names in hand: of a walk and a change the first, of a rename the source and the
    /// target.
    /// On the heap: a kernel stack is small.
    var names: Table<NameBytes>
    /// Slashes behind them: what they name must be a directory.
    var firstHasSlash = false
    var secondHasSlash = false
    var keepsTarget = false

    /// `names` has room for two.
    init(_ credential: consuming Ref<Credential>, _ names: consuming Table<NameBytes>) {
        self.credential = credential
        self.names = names
    }

    // MARK: Vnodes

    borrowing func number(of node: borrowing Use<Vnode>) -> UInt64 { node.object.id }
    borrowing func isDirectory(_ node: borrowing Use<Vnode>) -> Bool { node.object.kind == .directory }
    borrowing func rootNumber(of node: borrowing Use<Vnode>) -> UInt64 { node.object.mount.object.rootId }
    borrowing func share(_ node: borrowing Use<Vnode>) -> Use<Vnode> { node.share() }
    borrowing func end(_ node: consuming Use<Vnode>, _ context: inout Sleepable) { node.end(&context) }
    borrowing func vnode(_ id: UInt64, near: borrowing Use<Vnode>, _ context: inout Sleepable)
        throws(Refusal) -> Use<Vnode> {
        try near.object.mount.object.vnode(id, .none, &context)
    }

    // MARK: Locks

    borrowing func withShared<R: ~Copyable>(
        _ node: borrowing Use<Vnode>, _ context: inout Sleepable,
        _ body: (borrowing LockedVnode, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try node.object.withShared(&context, body)
    }
    borrowing func withExclusive<R: ~Copyable>(
        _ node: borrowing Use<Vnode>, _ context: inout Sleepable,
        _ body: (inout LockedVnode, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try node.object.withExclusive(&context, body)
    }
    borrowing func withFiles<R: ~Copyable>(
        _ first: borrowing Use<Vnode>, _ second: borrowing Use<Vnode>, _ context: inout Sleepable,
        _ body: (inout LockedVnode, inout LockedVnode, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try first.object.withExclusive(and: second.object, &context, body)
    }
    borrowing func withRenames<R: ~Copyable>(
        of node: borrowing Use<Vnode>, _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try node.object.mount.object.renames.withExclusive(&context) { (_, context) throws(Refusal) in
            try body(&context)
        }
    }

    // MARK: Names

    borrowing func search(_ directory: borrowing LockedVnode, _ context: inout Sleepable) throws(Refusal) {
        _ = try searching(directory, credential.object)
    }

    private borrowing func searching(_ directory: borrowing LockedVnode, _ who: borrowing Credential)
        throws(Refusal) -> Authorized<Search<VnodeAttributes>> {
        let attributes = try directory.attributes(dead: .ENOTDIR)
        return try refusing { () throws(Errno) in try authorize(.search(), who, on: attributes) }
    }

    borrowing func lookup(
        _ slot: NameSlot, in directory: borrowing LockedVnode, isOurs: Bool, _ context: inout Sleepable
    ) throws(Refusal) -> UInt64 {
        if isOurs {
            let kernel = Credential.root()
            return try lookUp(slot, directory, try searching(directory, kernel), &context)
        }
        return try lookUp(slot, directory, try searching(directory, credential.object), &context)
    }

    // A name in the table is borrowed only for the call that it is given to.
    private borrowing func lookUp(
        _ slot: NameSlot, _ directory: borrowing LockedVnode,
        _ token: consuming Authorized<Search<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) -> UInt64 {
        switch slot {
        case .first: return try directory.lookup(names[0].name, token, &context)
        case .second: return try directory.lookup(names[1].name, token, &context)
        case .parent:
            let dots: StaticString = ".."
            return try directory.lookup(Name(checked: dots.bytes), token, &context)
        }
    }

    borrowing func find(
        _ slot: NameSlot, for purpose: Purpose, in directory: inout LockedVnode, _ places: inout VnodePlaces,
        _ context: inout Sleepable
    ) throws(Refusal) -> UInt64? {
        // A dead vnode in a rename is `EXDEV`, as on stock.
        if directory.isDead && (purpose == .renameFrom || purpose == .renameTo) { throw .errno(.EXDEV) }
        let token = try searching(directory, credential.object)
        // The layer finds no `..`.
        precondition(slot != .parent, "a change of ..")
        switch try directory.find(names[slot == .second ? 1 : 0].name, for: purpose, token, &context) {
        case .found(let id, let place):
            keep(place, slot, &places)
            return id
        case .absent(let place):
            keep(place, slot, &places)
            return nil
        }
    }

    private borrowing func keep(_ place: consuming Place, _ slot: NameSlot, _ places: inout VnodePlaces) {
        switch slot {
        case .first: places.first = consume place
        case .second: places.second = consume place
        case .parent: panic("a place for ..")
        }
    }

    // MARK: Checks

    /// Permission to change the names of a directory. `EROFS` comes here, where stock has it:
    /// behind `ENOENT` and `EEXIST`.
    borrowing func writing(_ directory: borrowing LockedVnode, _ context: inout Sleepable)
        throws(Refusal) -> Authorized<Access<VnodeAttributes>> {
        let attributes = try directory.attributes(dead: .ENOTDIR)
        if directory.vnode.mount.object.isReadOnly(&context) { throw .errno(.EROFS) }
        return try refusing { () throws(Errno) in try authorize(.access(.write), credential.object, on: attributes) }
    }

    borrowing func mayChange(_ directory: borrowing LockedVnode, _ context: inout Sleepable) throws(Refusal) {
        _ = try writing(directory, &context)
    }

    borrowing func settle(_ directory: inout LockedVnode, _ context: inout Sleepable) {
        // The change is made: an error here has nobody to go to.
        do throws(Refusal) { try directory.settle(&context) } catch {}
    }

    private borrowing func checkSticky(_ directory: borrowing LockedVnode, _ file: borrowing LockedVnode)
        throws(Refusal) {
        let above = try directory.attributes(dead: .ENOTDIR).fileAttributes
        let below = try file.attributes().fileAttributes
        try refusing { () throws(Errno) in try checkRemoval(of: below, from: above, by: credential.object) }
    }

    /// Whether something is mounted on it, as far as the lock that it is held with lasts.
    private borrowing func isCovered(_ file: borrowing LockedVnode, _ context: inout Sleepable) -> Bool {
        file.vnode.life.withLock(&context) { life, _ in
            switch life.covering {
            case .some: return true
            case .none: return false
            }
        }
    }

    borrowing func mayRemove(
        _ kind: RemoveKind, _ directory: borrowing LockedVnode, _ file: borrowing LockedVnode,
        _ context: inout Sleepable
    ) throws(Refusal) {
        try checkSticky(directory, file)
        let isDirectory = file.vnode.kind == .directory
        switch kind {
        case .file:
            if firstHasSlash && !isDirectory { throw .errno(.ENOTDIR) }
            if isDirectory { throw .errno(.EPERM) }
        case .directory:
            if !isDirectory { throw .errno(.ENOTDIR) }
            if isCovered(file, &context) { throw .errno(.EBUSY) }
        }
    }

    borrowing func remove(
        _ kind: RemoveKind, _ directory: inout LockedVnode, _ file: inout LockedVnode, _ places: inout VnodePlaces,
        _ context: inout Sleepable
    ) throws(Refusal) {
        guard let place = places.first.take() else { panic("a removal without a place") }
        let token = try writing(directory, &context)
        switch kind {
        case .file: try directory.remove(names[0].name, at: place, &file, token, &context)
        case .directory: try directory.removeDirectory(names[0].name, at: place, &file, token, &context)
        }
    }

    // MARK: Rename

    borrowing func checkKinds(isSourceDirectory: Bool, isTargetDirectory: Bool?) throws(Refusal) {
        if firstHasSlash && !isSourceDirectory { throw .errno(.ENOTDIR) }
        guard let isTargetDirectory else {
            if secondHasSlash && !isSourceDirectory { throw .errno(.ENOENT) }
            return
        }
        if secondHasSlash && !isTargetDirectory { throw .errno(.ENOTDIR) }
        if keepsTarget { throw .errno(.EEXIST) }
        if isSourceDirectory && !isTargetDirectory { throw .errno(.ENOTDIR) }
        if !isSourceDirectory && isTargetDirectory { throw .errno(.EISDIR) }
    }

    borrowing func checkSource(
        _ directory: borrowing LockedVnode, _ source: borrowing LockedVnode, moves: Bool, _ context: inout Sleepable
    ) throws(Refusal) {
        if source.isDead { throw .errno(.EXDEV) }
        try checkSticky(directory, source)
        if isCovered(source, &context) { throw .errno(.EXDEV) }
        // Its `..` changes.
        if moves && source.vnode.kind == .directory {
            let attributes = try source.attributes()
            _ = try refusing { () throws(Errno) in
                try authorize(.access(.write), credential.object, on: attributes)
            }
        }
    }

    borrowing func checkTarget(
        _ directory: borrowing LockedVnode, _ target: borrowing LockedVnode, _ context: inout Sleepable
    ) throws(Refusal) {
        if target.isDead { throw .errno(.EXDEV) }
        try checkSticky(directory, target)
        if isCovered(target, &context) { throw .errno(.EXDEV) }
    }

    borrowing func rename(
        _ directory: inout LockedVnode, _ source: inout LockedVnode, _ places: inout VnodePlaces,
        _ context: inout Sleepable
    ) throws(Refusal) {
        guard let from = places.first.take(), let to = places.second.take() else { panic("a rename without places") }
        var nodes = RenameSet(&directory, &source, isOneDirectory: true, hasTarget: false)
        try nodes.rename(names[0].name, at: from, names[1].name, at: to, &context)
    }
    borrowing func rename(
        _ directory: inout LockedVnode, _ source: inout LockedVnode, replacing target: inout LockedVnode,
        _ places: inout VnodePlaces, _ context: inout Sleepable
    ) throws(Refusal) {
        guard let from = places.first.take(), let to = places.second.take() else { panic("a rename without places") }
        var nodes = RenameSet(&directory, &source, isOneDirectory: true, hasTarget: true)
        nodes.add(&target)
        try nodes.rename(names[0].name, at: from, names[1].name, at: to, &context)
    }
    borrowing func rename(
        from: inout LockedVnode, to: inout LockedVnode, _ source: inout LockedVnode, _ places: inout VnodePlaces,
        _ context: inout Sleepable
    ) throws(Refusal) {
        guard let old = places.first.take(), let new = places.second.take() else { panic("a rename without places") }
        var nodes = RenameSet(&from, &source, isOneDirectory: false, hasTarget: false)
        nodes.add(&to)
        try nodes.rename(names[0].name, at: old, names[1].name, at: new, &context)
    }
    borrowing func rename(
        from: inout LockedVnode, to: inout LockedVnode, _ source: inout LockedVnode,
        replacing target: inout LockedVnode, _ places: inout VnodePlaces, _ context: inout Sleepable
    ) throws(Refusal) {
        guard let old = places.first.take(), let new = places.second.take() else { panic("a rename without places") }
        var nodes = RenameSet(&from, &source, isOneDirectory: false, hasTarget: true)
        nodes.add(&to)
        nodes.add(&target)
        try nodes.rename(names[0].name, at: old, names[1].name, at: new, &context)
    }
}
