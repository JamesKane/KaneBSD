// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Synchronization

/// A file as the kernel knows it, whatever its filesystem (docs/lld/vnode-layer.md, A vnode's
/// life). A `Use` keeps it active, and a `Ref` only its memory.
///
/// `withShared`, `withExclusive` and `tryExclusive` lock it, for the layer. A filesystem's own
/// are below.
public struct Vnode: ~Copyable, Used, GroupLocked {
    public let references = RefCount()
    public let uses = UseCount()
    /// Set once, with the node, before anybody else finds the vnode.
    private let kindWord = Atomic<UInt8>(VnodeKind.file.rawValue)
    public let mount: Ref<Mount>
    /// The inode number, or what stands for it.
    public let id: UInt64
    /// The filesystem's node, and the lock. Empty: the vnode is dead.
    public let guarded: Guarded
    /// What the filesystem last said to `needsLastUse`.
    private let isLastUseDue = Atomic<UInt64>(0)
    let life = SpinLock(Life())
    /// For reading and writing (`ReadWrite`).
    let ranges = SpinLock(RangeList<KernelWorld>(KernelWorld()))
    /// `flock`'s (`FileLocks`).
    let advisory = SpinLock(AdvisoryLocks())

    /// Without a node: *making*.
    init(_ mount: consuming Ref<Mount>, id: UInt64, _ lock: consuming Ref<GroupLock>) {
        self.mount = mount
        self.id = id
        guarded = Guarded(lock)
    }

    // Relaxed: the table's lock, under which the vnode is found, comes after the store.
    public var kind: VnodeKind { VnodeKind(rawValue: kindWord.load(ordering: .relaxed))! }
    func setKind(_ kind: VnodeKind) { kindWord.store(kind.rawValue, ordering: .relaxed) }

    /// Relaxed: whoever has the last use sees what was stored before the others went.
    var needsLastUse: Bool { isLastUseDue.load(ordering: .relaxed) != 0 }

    /// The filesystem is asked while its node is still locked, so nobody has to look at the
    /// node without.
    public static func willUnlock(_ held: borrowing LockedVnode) {
        let isDue = held.isDead ? false : held.vnode.mount.object.type.object.functions.needsLastUse(held, ())
        held.vnode.isLastUseDue.store(isDue ? 1 : 0, ordering: .relaxed)
    }

    public static func giveBackLast(_ vnode: consuming Ref<Vnode>, _ context: inout Sleepable) {
        let mount = vnode.object.mount.share()
        mount.object.giveBackLast(vnode, .here, &context)
    }

    // For filesystems, which lock vnodes of their own. Nil when the vnode is dead. A panic for
    // another filesystem's.

    public borrowing func withShared<F: FileSystem, R: ~Copyable, E: Error>(
        _: F.Type, _ context: inout Sleepable, _ body: (borrowing Locked<F>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R? {
        try withShared(&context) { (locked, context) throws(E) -> R? in
            if locked.isDead { return nil }
            return try locked.with(F.self) { (locked) throws(E) -> R in try body(locked, &context) }
        }
    }

    public borrowing func withExclusive<F: FileSystem, R: ~Copyable, E: Error>(
        _: F.Type, _ context: inout Sleepable, _ body: (inout Locked<F>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R? {
        try withExclusive(&context) { (locked, context) throws(E) -> R? in
            if locked.isDead { return nil }
            return try locked.withChange(F.self) { (locked) throws(E) -> R in try body(&locked, &context) }
        }
    }

    /// Nil also when the lock is not to be had at once.
    public borrowing func tryExclusive<F: FileSystem, R: ~Copyable, E: Error>(
        _: F.Type, _ context: inout Sleepable, _ body: (inout Locked<F>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R? {
        let tried = try tryExclusive(&context) { (locked, context) throws(E) -> R? in
            if locked.isDead { return nil }
            return try locked.withChange(F.self) { (locked) throws(E) -> R in try body(&locked, &context) }
        }
        guard let result = consume tried else { return nil }
        return result
    }
}

/// What may change of a vnode without its lock.
struct Life: ~Copyable {
    /// This and what follows, down to `nextPutOff`, only under the lock of the mount's table.
    var stage = Stage.making
    var isCondemned = false
    /// The next of the same bucket of the table, and when this one was entered.
    var next: Ref<Vnode>? = nil
    var serial: UInt64 = 0
    /// The next of those whose last use was put off.
    var nextPutOff: Ref<Vnode>? = nil
    /// What is mounted on this directory.
    var covering: Ref<Mount>? = nil
    /// How many have it open for writing, and how many run it. Never both.
    var writers: UInt32 = 0
    var runners: UInt32 = 0
}

extension Vnode {
    /// For who opens it for writing. `ETXTBSY` while somebody runs it.
    public borrowing func addWriter(_ context: inout Sleepable) throws(Errno) {
        let isRun = life.withLock(&context) { life, _ in
            if life.runners != 0 { return true }
            life.writers += 1
            return false
        }
        if isRun { throw .ETXTBSY }
    }
    public borrowing func removeWriter(_ context: inout Sleepable) {
        life.withLock(&context) { life, _ in
            precondition(life.writers != 0)
            life.writers -= 1
        }
    }
    /// For who runs it. `ETXTBSY` while somebody has it open for writing.
    public borrowing func addRunner(_ context: inout Sleepable) throws(Errno) {
        let isWritten = life.withLock(&context) { life, _ in
            if life.writers != 0 { return true }
            life.runners += 1
            return false
        }
        if isWritten { throw .ETXTBSY }
    }
    public borrowing func removeRunner(_ context: inout Sleepable) {
        life.withLock(&context) { life, _ in
            precondition(life.runners != 0)
            life.runners -= 1
        }
    }
}

/// What a file's memory object keeps: the use of its vnode, which dropping this gives back.
private struct KeptVnode: ~Copyable {
    let use: Use<Vnode>
    // As `VnodeFile`: without it the compiler (6.4.4) fails over the type's metadata.
    deinit {}
}

extension Use where Object == Vnode {
    /// A use of the memory object of its file's data, for a mapping (A file's memory). The
    /// object keeps this use of the vnode until it has no use left. `ENODEV` for a dead
    /// vnode, and where the filesystem offers none; `ENOMEM`.
    public consuming func memoryUse(_ context: inout Sleepable) throws(Errno) -> Use<MemoryObject> {
        let memory = object.withShared(&context) { (locked, _) -> Ref<MemoryObject>? in
            if locked.isDead { return nil }
            return locked.vnode.mount.object.type.object.functions.memory(locked, ())
        }
        guard let memory else {
            end(&context)
            throw .ENODEV
        }
        return memory.use(keeping: try Erased(KeptVnode(use: self)), &context)
    }
}
