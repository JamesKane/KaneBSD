// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Synchronization

/// Tells the write sections apart in a thread's list of what it holds. Odd, as no address of
/// a lock is.
private let writeSections = Atomic<UInt64>(1)

/// A filesystem at work. A vnode has a `Ref` to it.
public struct Mount: Counted, ~Copyable {
    public let references = RefCount()
    public let type: Ref<FileSystemType>
    /// Stock's `f_fsid`, and `st_dev` of all its files.
    public let number: UInt64
    /// The filesystem's own state.
    private let volume: Erased

    /// The table of vnodes.
    let names: SpinLock<MountNames>
    let writes: SpinLock<WriteGate<KernelWorld>>
    let crossings: SpinLock<Crossings<KernelWorld>>
    let writeNumber: UInt64
    /// Held by a rename between two directories of this mount, so that no directory changes
    /// its parent meanwhile.
    let renames = SharedLock(UInt8(0), reason: "renames", order: .renames)
    /// The next in the list of mounts, and when this one joined it. `MountTable`'s.
    let link = SpinLock(MountLink())
    /// The last I/O error that nobody could be told of.
    private let error = Atomic<UInt32>(0)

    /// `ENOMEM`. `F` is what `type` was made of.
    public init<F: FileSystem>(
        _: F.Type, _ type: consuming Ref<FileSystemType>, _ volume: consuming F.Volume, number: UInt64
    ) throws(Errno) {
        // Both may fail, and come before anything of this is made.
        let table = try MountNames()
        let erased = try Erased(volume)
        self.volume = erased
        self.type = type
        self.number = number
        names = SpinLock(table, rank: .vnodeTable)
        writes = SpinLock(WriteGate(KernelWorld()))
        crossings = SpinLock(Crossings(KernelWorld()))
        writeNumber = writeSections.wrappingAdd(2, ordering: .relaxed).oldValue
    }

    /// The filesystem's own state. A panic for another filesystem's.
    public subscript<F: FileSystem>(volumeOf _: F.Type) -> F.Volume {
        borrow { volume[as: F.Volume.self] }
    }

    /// Zero for none.
    public var lastError: UInt32 { error.load(ordering: .relaxed) }
    func keep(_ errno: Errno) {
        error.store(UInt32(truncatingIfNeeded: errno.rawValue), ordering: .relaxed)
        log("mount \(number): error \(errno.rawValue) at the end of a file")
    }
}

// For the layer and for filesystems.
extension Mount {
    /// The vnode of a number, made by the filesystem's `node` if there is none. `EBUSY`
    /// during a forced unmount.
    public borrowing func vnode(_ id: UInt64, _ options: FindOptions = .none, _ context: inout Sleepable) throws(Refusal)
        -> Use<Vnode> {
        try find(id, options, &context, fill: { (vnode, context) throws(Refusal) in
            var id = vnode.object.id, nothing: Void = ()
            let made = try type.object.functions.node(self, &id, &nothing, &context)
            vnode.object.setKind(made.kind)
            var node: Erased? = made.takeNode()
            // Nobody else has it, so this never waits, and may be done in any order.
            let isDone: Void? = vnode.object.tryExclusive(&context) { held, _ in held.putContent(node.take()!) }
            guard case .some = isDone else { panic("a vnode that is being made is locked") }
        }, use: { vnode in Use(new: vnode) })
    }

    /// A vnode for a new file, whose node the filesystem has made. Nobody finds it before
    /// `body`, which has it locked, has returned. If that throws, it is thrown away.
    public borrowing func make<F: FileSystem>(
        _: F.Type, _ id: UInt64, _ new: consuming NewVnode<F.Node>, _ context: inout Sleepable,
        _ body: (inout Locked<F>, inout Sleepable) throws(Refusal) -> Void
    ) throws(Refusal) -> Use<Vnode> {
        var new: NewVnode<F.Node>? = new
        return try make(id, &context, fill: { (vnode, context) throws(Refusal) in
            let made = try new.take()!.erased()
            vnode.object.setKind(made.kind)
            var node: Erased? = made.takeNode()
            let done: Void? = try vnode.object.tryExclusive(&context) { (held, context) throws(Refusal) in
                held.putContent(node.take()!)
                do throws(Refusal) {
                    try held.withChange(F.self) { (held) throws(Refusal) in try body(&held, &context) }
                } catch {
                    // The node ends with the lock still held, as every node does.
                    _ = held.takeContent()
                    throw error
                }
            }
            guard case .some = done else { panic("a vnode that is being made is locked") }
        }, use: { vnode in Use(new: vnode) })
    }

    /// Lends each vnode in turn. Those that come or go meanwhile may be missed.
    public borrowing func forEachVnode<E: Error>(
        _ context: inout Sleepable, _ body: (borrowing Use<Vnode>, inout Sleepable) throws(E) -> Void
    ) throws(E) {
        var cursor = TableCursor()
        while let vnode = nextUser(&cursor, &context) {
            do throws(E) {
                try body(vnode, &context)
            } catch {
                vnode.end(&context)
                throw error
            }
            vnode.end(&context)
        }
    }

    /// Throws away the vnode of this number if nobody uses it, as who needs the memory does.
    @discardableResult
    public borrowing func reclaim(_ id: UInt64, _ context: inout Sleepable) -> Bool {
        let found: Ref<Vnode>? = inNames(&context) { names, spinning in names.find(id, &spinning) }
        guard let vnode = found else { return false }
        return reclaimCached(vnode, &context)
    }

    /// In the write section, which every change enters before it locks a vnode. Entering
    /// waits while the mount is suspended, and that wait ends only for `end`. `EROFS` on a
    /// mount that is read-only.
    public borrowing func withWrites<R: ~Copyable>(
        _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try withWriteSection(&context) { (context) throws(Refusal) -> R in
            if isReadOnly(&context) { throw .errno(.EROFS) }
            return try body(&context)
        }
    }

    /// The same without the look at read-only, for a change that has other errors to give
    /// before `EROFS`. The mount cannot be remounted while it is inside.
    borrowing func withWriteSection<R: ~Copyable>(
        _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        willTake(.writeSection, writeNumber)
        defer { hasReleased(writeNumber) }
        try refusing { () throws(Errno) in try enterFirst(&context) }
        defer { leaveFirst(&context) }
        return try body(&context)
    }
}

/// `revoke`, and the like: the node goes, whatever uses there are. The caller holds no vnode.
public func kill(_ vnode: borrowing Use<Vnode>, _ context: inout Sleepable) {
    precondition(!heldLocks().holds(from: .vnode), "a kill by a thread that holds a vnode")
    let reference = vnode.reference()
    let mount = reference.object.mount.share()
    mount.object.kill(reference, &context)
}

/// What the life of this mount's vnodes runs on.
extension Mount: LifeWorld {
    typealias Threads = KernelWorld

    var threads: KernelWorld { KernelWorld() }
    borrowing func withNames<R: ~Copyable>(_ body: (borrowing SpinLock<MountNames>) -> R) -> R { body(names) }
    borrowing func withGate<R: ~Copyable>(_ body: (borrowing SpinLock<WriteGate<KernelWorld>>) -> R) -> R {
        body(writes)
    }
    borrowing func withCrossings<R: ~Copyable>(_ body: (borrowing SpinLock<Crossings<KernelWorld>>) -> R) -> R {
        body(crossings)
    }

    borrowing func newVnode(_ id: UInt64, _ context: inout Sleepable) throws(Refusal) -> Ref<Vnode> {
        let found: Ref<Mount>? = names.withLock(&context) { names, _ in
            switch names.mount {
            case .some(let mount): return mount.share()
            case .none: return nil
            }
        }
        // Not mounted, or unmounted by now.
        guard let mount = found else { throw .errno(.EBUSY) }
        guard let lock = Ref(GroupLock(reason: "vnode", order: .vnode)),
              let vnode = Ref(Vnode(mount, id: id, lock)) else { throw .errno(.ENOMEM) }
        return vnode
    }

    borrowing func locked(
        _ vnode: borrowing Ref<Vnode>, waits: Bool, asks: Bool, _ context: inout Sleepable,
        _ isToGo: (LastUseResult, inout Sleepable) -> Bool
    ) -> Looked {
        if waits {
            return vnode.object.withExclusive(&context) { held, context in
                underExclusive(&held, asks: asks, &context, isToGo)
            }
        }
        let looked = vnode.object.tryExclusive(&context) { held, context in
            underExclusive(&held, asks: asks, &context, isToGo)
        }
        return looked ?? .busy
    }

    private borrowing func underExclusive(
        _ held: inout LockedVnode, asks: Bool, _ context: inout Sleepable,
        _ isToGo: (LastUseResult, inout Sleepable) -> Bool
    ) -> Looked {
        var result = LastUseResult.notAsked
        if asks && !held.isDead {
            do throws(Refusal) {
                result = try held.lastUse(&context) == .reclaim ? .reclaim : .keep
            } catch {
                switch error {
                case .lookAgain(let work): return .again(work)
                case .errno(let errno):
                    keep(errno)
                    result = .failed
                }
            }
        }
        if isToGo(result, &context) && !held.isDead {
            // The file's memory object: its pages are written back here, and it is marked dead.
            held.reclaim(&context)
        }
        return .done
    }

    borrowing func beforeRetry(_ work: Retry?, _ context: inout Sleepable) {
        guard var work = work else { return }
        if case .memory = work {
            // There is no wait for memory yet: a moment, and try again.
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
            return
        }
        var nothing: Void = ()
        type.object.functions.beforeRetry(self, &work, &nothing, &context)
    }

    borrowing func mustPutOff() -> Bool { isOnEnder() || !heldLocks().isEmpty }
    borrowing func notePutOff(_ context: inout Sleepable) { wakeVnodeEnder(&context) }
    borrowing func fault(_ what: StaticString) { panic("vnodes: \(what)") }
    borrowing func warn(_ what: StaticString) { log("vnodes: \(what)") }

    borrowing func finishDroppedUses(_ context: inout Sleepable) { finishDropped(&context) }
    borrowing func unmountFilesystem(_ context: inout Sleepable) {
        var nothing: Void = (), more: Void = ()
        type.object.functions.unmount(self, &nothing, &more, &context)
    }

    borrowing func uncover(_ context: inout Sleepable) {
        let found: Ref<Vnode>? = names.withLock(&context) { names, _ in
            switch names.covered {
            case .some(let directory): return directory.reference()
            case .none: return nil
            }
        }
        guard let directory = found else { return }
        let old = directory.object.life.withLock(&context) { life, _ in life.covering.take() }
        _ = consume old
    }

    /// The number of the root directory.
    var rootId: UInt64 { type.object.functions.root(self, ()) }
}
