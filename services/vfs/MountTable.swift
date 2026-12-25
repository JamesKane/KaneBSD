// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The mounts, and what covers what (docs/lld/vnode-layer.md, Mounts).

/// A mount's place in the list of them.
struct MountLink: ~Copyable {
    var next: Ref<Mount>? = nil
    var serial: UInt64 = 0
}

private struct Chain: ~Copyable {
    var first: Ref<Mount>? = nil
    var joined: UInt64 = 0
}

struct MountTable: ~Copyable {
    /// Held by who mounts, unmounts or remounts.
    let changes = SharedLock(UInt8(0), reason: "mounts", order: .mounts)
    /// The chain itself, for who only walks it. Before the links in the order of spin locks.
    private let chain = SpinLock(Chain(), rank: .vnodeTable)

    func add(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) {
        chain.withLock(&context) { chain, spinning in
            chain.joined += 1
            let serial = chain.joined
            var old = exchange(&chain.first, with: mount.share())
            mount.object.link.withLock(&spinning) { link, _ in
                link.serial = serial
                let none = exchange(&link.next, with: old.take())
                _ = consume none
            }
        }
    }

    /// The caller has a reference, so none that is dropped here is the last.
    func remove(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) {
        let wanted = mount.address
        chain.withLock(&context) { chain, spinning in
            var after = mount.object.link.withLock(&spinning) { link, _ in link.next.take() }
            var at = chain.first.sharedMount()
            if at.isMount(wanted) {
                let old = exchange(&chain.first, with: after.take())
                _ = consume old
                return
            }
            while let before = at.take() {
                let isFound = before.object.link.withLock(&spinning) { link, _ in
                    if !link.next.isMount(wanted) {
                        at = link.next.sharedMount()
                        return false
                    }
                    let old = exchange(&link.next, with: after.take())
                    _ = consume old
                    return true
                }
                if isFound { return }
            }
        }
    }

    /// The next one of a walk: the newest first, and each is seen once.
    func next(before: inout UInt64, _ context: inout Sleepable) -> Ref<Mount>? {
        chain.withLock(&context) { chain, spinning in
            var at = chain.first.sharedMount()
            while let mount = at.take() {
                let serial = mount.object.link.withLock(&spinning) { link, _ in
                    at = link.next.sharedMount()
                    return link.serial
                }
                if serial < before {
                    before = serial
                    return mount
                }
            }
            return nil
        }
    }
}

extension Optional where Wrapped == Ref<Mount> {
    borrowing func sharedMount() -> Ref<Mount>? {
        switch self {
        case .some(let mount): return mount.share()
        case .none: return nil
        }
    }
    borrowing func isMount(_ address: UInt) -> Bool {
        switch self {
        case .some(let mount): return mount.address == address
        case .none: return false
        }
    }
}

let mountTable = Late<MountTable>()

/// Once, after `startEnder` and before the first mount.
public func startMounts(_ context: inout Sleepable) throws(Errno) {
    try mountTable.start(MountTable())
    try startVnodeEnder(&context)
}

/// Mounts `mount` on a directory, or nowhere, as the root filesystem. `EBUSY` if something is
/// mounted there already, `ENOTDIR`, `ENOENT` for a directory that is dead, and `ENOMEM`.
/// The use of the directory is kept until the unmount.
public func addMount(
    _ mount: consuming Mount, on directory: consuming Use<Vnode>?, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    var directory: Use<Vnode>? = directory
    guard let made = Ref(mount) else {
        directory.take()?.end(&context)
        throw .ENOMEM
    }
    var failure: Errno? = nil
    mountTable.value.changes.withExclusive(&context) { _, context in
        if let covered = directory.take() {
            // With the directory locked: removing and renaming it take the same lock.
            let result: Errno? = covered.object.withExclusive(&context) { held, context in
                if held.isDead { return .ENOENT }
                if held.vnode.kind != .directory { return .ENOTDIR }
                var new: Ref<Mount>? = made.share()
                return held.vnode.life.withLock(&context) { life, _ in
                    switch life.covering {
                    case .some: return .EBUSY
                    case .none: break
                    }
                    let none = exchange(&life.covering, with: new.take())
                    _ = consume none
                    return nil
                }
            }
            if let result {
                failure = result
                directory = consume covered
                return
            }
            var kept: Use<Vnode>? = covered
            made.object.names.withLock(&context) { names, _ in
                let none = exchange(&names.covered, with: kept.take())
                _ = consume none
            }
        }
        var own: Ref<Mount>? = made.share()
        made.object.names.withLock(&context) { names, _ in
            let none = exchange(&names.mount, with: own.take())
            _ = consume none
        }
        mountTable.value.add(made, &context)
    }
    if let failure {
        directory.take()?.end(&context)
        throw failure
    }
    return made
}

/// Unmounts. Without `isForced`, `EBUSY` if a vnode of it is in use, and then nobody has seen
/// anything. `EINVAL` if it is not mounted. The caller holds no lock that sleeps.
public func removeMount(_ mount: borrowing Ref<Mount>, isForced: Bool, _ context: inout Sleepable) throws(Errno) {
    var failure: Errno? = nil
    var covered: Use<Vnode>? = nil
    mountTable.value.changes.withExclusive(&context) { _, context in
        let isMounted = mount.object.names.withLock(&context) { names, _ in
            switch names.mount {
            case .some: return true
            case .none: return false
            }
        }
        if !isMounted {
            failure = .EINVAL
            return
        }
        do throws(Errno) {
            try mount.object.unmount(isForced: isForced, &context)
        } catch {
            failure = error
            return
        }
        mountTable.value.remove(mount, &context)
        var own = mount.object.names.withLock(&context) { names, _ in
            let directory = names.covered.take()
            let own = names.mount.take()
            var box: Use<Vnode>? = directory
            return Taken(box.take(), own)
        }
        covered = own.directory.take()
    }
    // Outside the list's lock, so that its `lastUse` need not be put off.
    covered.take()?.end(&context)
    if let failure { throw failure }
}

/// What leaves a mount under its table's lock, to be ended after it.
private struct Taken: ~Copyable {
    var directory: Use<Vnode>?
    let own: Ref<Mount>?
    init(_ directory: consuming Use<Vnode>?, _ own: consuming Ref<Mount>?) {
        self.directory = directory
        self.own = own
    }
}

/// Makes a mount read-only, or writable again. Writers are waited for, and what is only in
/// memory is written before no more changes are let in.
public func remountMount(_ mount: borrowing Ref<Mount>, isReadOnly: Bool, _ context: inout Sleepable) throws(Errno) {
    var failure: Errno? = nil
    mountTable.value.changes.withExclusive(&context) { _, context in
        mount.object.finishDroppedUses(&context)
        mount.object.finishPutOff(&context)
        mount.object.suspendWrites(&context)
        if isReadOnly {
            var nothing: Void = (), more: Void = ()
            do throws(Refusal) {
                try mount.object.type.object.functions.synchroniseAll(mount.object, &nothing, &more, &context)
            } catch {
                if case .errno(let errno) = error { failure = errno } else { failure = .EBUSY }
            }
        }
        if failure == nil { mount.object.setReadOnly(isReadOnly, &context) }
        mount.object.resumeWrites(&context)
    }
    if let failure { throw failure }
}

/// The directory above a mount's root: what it is mounted on. Nil for the root filesystem.
public func coveredDirectory(of mount: borrowing Ref<Mount>, _ context: inout Sleepable) -> Use<Vnode>? {
    mount.object.names.withLock(&context) { names, _ in
        switch names.covered {
        case .some(let directory): return directory.share()
        case .none: return nil
        }
    }
}

/// The root of what is mounted on a directory, and on that, if anything is. Nil when nothing
/// is. The caller holds no vnode, and is not in a write section.
public func crossMounts(at directory: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Refusal) -> Use<Vnode>? {
    var root: Use<Vnode>? = nil
    var at = directory.reference()
    while true {
        let found: Ref<Mount>? = at.object.life.withLock(&context) { life, _ in life.covering.sharedMount() }
        guard let mount = found else { break }
        // Gone: what covers the directory has changed.
        if !mount.object.enterCrossing(&context) { continue }
        var next: Use<Vnode>? = nil
        do throws(Refusal) {
            next = try mount.object.vnode(mount.object.rootId, .none, &context)
        } catch {
            mount.object.leaveCrossing(&context)
            // Nothing is held: what it asks for is done here, and the root asked for again.
            if case .lookAgain = error {
                mount.object.prepareRetry(error, &context)
                continue
            }
            root.take()?.end(&context)
            throw error
        }
        mount.object.leaveCrossing(&context)
        at = next!.reference()
        root.take()?.end(&context)
        root = next.take()
    }
    return root
}
