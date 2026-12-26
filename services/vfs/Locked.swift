// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

/// A vnode of the filesystem F, locked by the running thread, with its node. Borrowed it is
/// held shared or exclusively; `inout` it is held exclusively. It cannot be kept.
public typealias Locked<F: FileSystem> = Held<Vnode, F>

extension Held where Object == Vnode, Kind: FileSystem {
    public var vnode: Vnode { borrow { object } }
    public var volume: Kind.Volume { borrow { object.mount.object[volumeOf: Kind.self] } }
    public var node: Kind.Node {
        borrow { content }
        mutate { &content }
    }
}

/// A locked vnode without its filesystem's types: what the layer has. Its methods are the
/// filesystem's functions. Each asks for the proof of permission that it needs, and has
/// stock's answer for a dead vnode.
///
/// The methods that change something are `mutating`, and only an exclusive lock lends it
/// `inout`.
public typealias LockedVnode = Held<Vnode, UnknownContent>

extension Held where Object == Vnode, Kind == UnknownContent {
    public var vnode: Vnode { borrow { object } }
    public var isDead: Bool { isEmpty }

    /// The filesystem's functions, or `errno` if the vnode is dead.
    private borrowing func functions(dead errno: Errno) throws(Refusal) -> FileSystemFunctions {
        if isDead { throw .errno(errno) }
        return vnode.mount.object.type.object.functions
    }

    private borrowing func check(_ token: borrowing Authorized<Access<VnodeAttributes>>, _ needed: AccessMode) {
        precondition(token.isFor(VnodeAttributes(only: identity)), "permission for another file")
        precondition(token.action.mode.contains(needed), "permission for something less")
    }
    private borrowing func check(_ token: borrowing Authorized<Search<VnodeAttributes>>) {
        precondition(token.isFor(VnodeAttributes(only: identity)), "permission for another directory")
    }

    // MARK: Shared

    /// What `authorize` asks about.
    public borrowing func attributes(dead errno: Errno = .EBADF) throws(Refusal) -> VnodeAttributes {
        VnodeAttributes(identity: identity, try functions(dead: errno).attributes(self, ()))
    }

    public borrowing func lookup(
        _ name: Name, _ token: consuming Authorized<Search<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) -> UInt64 {
        check(token)
        var name = name, nothing: Void = ()
        return try functions(dead: .ENOTDIR).lookup(self, &name, &nothing, &context)
    }

    /// How the device behind it is opened.
    public borrowing func device() throws(Refusal) -> DeviceOpener? {
        try functions(dead: .ENXIO).device(self, ())
    }

    /// The file's memory object, nil where the filesystem has none.
    public borrowing func memory() throws(Refusal) -> Ref<MemoryObject>? {
        try functions(dead: .ENXIO).memory(self, ())
    }

    public borrowing func status(_ context: inout Sleepable) throws(Refusal) -> FileStatus {
        var nothing: Void = (), more: Void = ()
        return try functions(dead: .EBADF).status(self, &nothing, &more, &context)
    }

    public borrowing func readLink(_ into: inout MutableRawSpan, _ context: inout Sleepable) throws(Refusal) -> Int {
        var nothing: Void = ()
        return try functions(dead: .EBADF).readLink(self, &into, &nothing, &context)
    }

    /// Of an open directory: permission was asked for as it was opened.
    public borrowing func readDirectory(
        from cookie: UInt64, _ entries: inout DirectoryEntries, _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        var cookie = cookie
        return try functions(dead: .EBADF).readDirectory(self, &entries, &cookie, &context)
    }

    /// The layer's own look, for which nobody is asked: the name of a directory in the one
    /// above it, as `__getcwd` needs.
    borrowing func lookupUnasked(_ name: Name, _ context: inout Sleepable) throws(Refusal) -> UInt64 {
        var name = name, nothing: Void = ()
        return try functions(dead: .ENOENT).lookup(self, &name, &nothing, &context)
    }

    /// Of an open file, as above.
    public borrowing func read(at: UInt64, _ data: inout DataMover, _ context: inout Sleepable) throws(Refusal) {
        var at = at
        try functions(dead: .ENXIO).read(self, &data, &at, &context)
    }

    public borrowing func limit(_ limit: PathLimit) throws(Refusal) -> Int64 {
        try functions(dead: .EBADF).limit(self, limit)
    }

    // MARK: Exclusive

    /// Where a name is or would go. The place is good for one change, in this hold.
    public mutating func find(
        _ name: Name, for purpose: Purpose, _ token: consuming Authorized<Search<VnodeAttributes>>,
        _ context: inout Sleepable
    ) throws(Refusal) -> Found {
        check(token)
        var name = name, purpose = purpose
        switch try functions(dead: .ENOTDIR).find(&self, &name, &purpose, &context) {
        case .found(let id, let place): return .found(id, place.stamped(directory: identity, hold: hold))
        case .absent(let place): return .absent(place.stamped(directory: identity, hold: hold))
        }
    }

    public mutating func create(
        _ name: Name, at place: consuming Place, _ new: NewNode,
        _ token: consuming Authorized<Access<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) -> Use<Vnode> {
        check(token, .write)
        var name = checked(name, place), new = new
        return try functions(dead: .ENOTDIR).create(&self, &name, &new, &context)
    }

    public mutating func makeLink(
        _ name: Name, at place: consuming Place, _ new: NewNode, text: RawSpan,
        _ token: consuming Authorized<Access<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) -> Use<Vnode> {
        check(token, .write)
        var name = checked(name, place), link = NewLink(new, text)
        return try functions(dead: .ENOTDIR).makeLink(&self, &name, &link, &context)
    }

    public mutating func link(
        _ name: Name, at place: consuming Place, _ file: inout LockedVnode,
        _ token: consuming Authorized<Access<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) {
        check(token, .write)
        var name = checked(name, place)
        try functions(with: file).link(&self, &name, &file, &context)
    }

    /// The token is for the directory. What the *sticky* bit asks beside it, the caller has
    /// seen to.
    public mutating func remove(
        _ name: Name, at place: consuming Place, _ file: inout LockedVnode,
        _ token: consuming Authorized<Access<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) {
        check(token, .write)
        var name = checked(name, place)
        try functions(with: file).remove(&self, &name, &file, &context)
    }

    public mutating func removeDirectory(
        _ name: Name, at place: consuming Place, _ directory: inout LockedVnode,
        _ token: consuming Authorized<Access<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) {
        check(token, .write)
        var name = checked(name, place)
        try functions(with: directory).removeDirectory(&self, &name, &directory, &context)
    }

    @_lifetime(copy name)
    borrowing func checked(_ name: Name, _ place: consuming Place) -> NameAndPlace {
        place.check(directory: identity, hold: hold)
        return NameAndPlace(name, place)
    }

    /// For a change that takes this directory and another vnode of the same mount.
    borrowing func functions(with other: borrowing LockedVnode) throws(Refusal) -> FileSystemFunctions {
        precondition(vnode.mount.address == other.vnode.mount.address, "two vnodes of different mounts")
        if other.isDead { throw .errno(.EBADF) }
        return try functions(dead: .ENOTDIR)
    }

    /// After every change of a directory, with nothing else locked. If it has died, there is
    /// nothing to settle.
    public mutating func settle(_ context: inout Sleepable) throws(Refusal) {
        if isDead { return }
        var nothing: Void = (), more: Void = ()
        try functions(dead: .EBADF).settle(&self, &nothing, &more, &context)
    }

    /// The token is for `administer`, or for `write` when only times are set to now.
    public mutating func setStatus(
        _ change: StatusChange, _ token: consuming Authorized<Access<VnodeAttributes>>, _ context: inout Sleepable
    ) throws(Refusal) {
        check(token, .none)
        var change = change, nothing: Void = ()
        try functions(dead: .EBADF).setStatus(&self, &change, &nothing, &context)
    }

    /// What a write by who may not keep them does to the set-ID bits. No permission is asked:
    /// it only takes away.
    mutating func clearSetIds(_ context: inout Sleepable) throws(Refusal) {
        let mode = try status(&context).mode
        if mode & 0o6000 == 0 { return }
        var change = StatusChange(), nothing: Void = ()
        change.mode = mode & ~0o6000
        try functions(dead: .EBADF).setStatus(&self, &change, &nothing, &context)
    }

    /// Of a file that is open for writing: permission was asked for as it was opened.
    public mutating func write(at: UInt64, _ data: inout DataMover, _ context: inout Sleepable) throws(Refusal) {
        var at = at
        try functions(dead: .ENXIO).write(&self, &data, &at, &context)
    }

    /// Of a file that is open for writing, or that the caller may write.
    public mutating func truncate(to size: UInt64, _ context: inout Sleepable) throws(Refusal) {
        var size = size, nothing: Void = ()
        try functions(dead: .EBADF).truncate(&self, &size, &nothing, &context)
    }

    public mutating func synchronise(dataOnly: Bool, _ context: inout Sleepable) throws(Refusal) {
        var dataOnly = dataOnly, nothing: Void = ()
        try functions(dead: .EBADF).synchronise(&self, &dataOnly, &nothing, &context)
    }

    // For the job "Life and mounts".

    /// The vnode is not dead.
    mutating func lastUse(_ context: inout Sleepable) throws(Refusal) -> Fate {
        var nothing: Void = (), more: Void = ()
        return try functions(dead: .EBADF).lastUse(&self, &nothing, &more, &context)
    }

    /// The node ends here, and from now on the vnode is dead.
    mutating func reclaim(_ context: inout Sleepable) {
        precondition(!isDead, "a dead vnode is reclaimed")
        var nothing: Void = (), more: Void = ()
        vnode.mount.object.type.object.functions.reclaim(&self, &nothing, &more, &context)
        _ = takeContent()
    }
}
