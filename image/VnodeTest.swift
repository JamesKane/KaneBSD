// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core
import KernelFoundation
import Security
import Synchronization
import Vfs

// The life of vnodes and mounts (docs/lld/vnode-layer.md, Tests): threads on all CPUs that
// find, make, drop, reclaim and kill the same few numbers of a filesystem in memory, while
// allocations fail and the mount is suspended and unmounted.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private struct Counts: ~Copyable {
    let nodes = Atomic<Int>(0)
    let endedNodes = Atomic<Int>(0)
    let volumes = Atomic<Int>(0)
    let endedVolumes = Atomic<Int>(0)
    let failures = Atomic<Int>(0)
    /// What the load has reached, for the log.
    let lastUses = Atomic<Int>(0)
    let freed = Atomic<Int>(0)
    let retries = Atomic<Int>(0)
    let kills = Atomic<Int>(0)
    let reclaims = Atomic<Int>(0)
    let made = Atomic<Int>(0)
    let busy = Atomic<Int>(0)
    let noMemory = Atomic<Int>(0)
    let readOnly = Atomic<Int>(0)
    let crossed = Atomic<Int>(0)
}
private let counts = Counts()

private func add(_ counter: borrowing Atomic<Int>) { counter.wrappingAdd(1, ordering: .relaxed) }
private func value(_ counter: borrowing Atomic<Int>) -> Int { counter.load(ordering: .relaxed) }
private func expect(_ isRight: Bool, _ what: StaticString) {
    if !isRight {
        add(counts.failures)
        log("    vnodes: \(what)")
    }
}

// MARK: The filesystem

private var rootId: UInt64 { 1 }
/// A directory to mount on.
private var placeId: UInt64 { 2 }
private var fileIds: Range<UInt64> { 3..<7 }

/// What a number is on the disk.
private enum Slot: UInt32 {
    case free, used
    /// It has no name, and is not freed yet.
    case removed
    /// Somebody makes a file with it.
    case claimed
}

private struct Disk: ~Copyable {
    var slots = InlineArray<8, UInt32>(repeating: Slot.used.rawValue)
}

private enum TestFs: FileSystem {
    struct Volume: ~Copyable {
        let disk = SpinLock(Disk())
        /// Draws the retries and the pauses.
        let draws = Atomic<UInt64>(1)
        /// Inside the first class of the write section, and inside a `lastUse`.
        let writers = Atomic<Int>(0)
        let enders = Atomic<Int>(0)
        /// `lastUse` waits this many milliseconds.
        let pause = Atomic<UInt64>(0)
        /// Whether the load is on: retries and errors at random.
        let isRough = Atomic<Bool>(false)

        init() { add(counts.volumes) }
        deinit { add(counts.endedVolumes) }

        func draw() -> UInt64 {
            var random = draws.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
            random ^= random >> 31
            return (random &* 0xbf58_476d_1ce4_e5b9) >> 24
        }
        borrowing func slot(_ id: UInt64, _ context: inout Sleepable) -> Slot {
            disk.withLock(&context) { disk, _ in Slot(rawValue: disk.slots[Int(id)])! }
        }
        borrowing func change(_ id: UInt64, from: Slot, to: Slot, _ context: inout Sleepable) -> Bool {
            disk.withLock(&context) { disk, _ in
                if disk.slots[Int(id)] != from.rawValue { return false }
                disk.slots[Int(id)] = to.rawValue
                return true
            }
        }
    }
    struct Node: ~Copyable {
        let id: UInt64
        /// Something that `lastUse` writes.
        var isDirty = false
        var isRemoved = false
        var isFreed = false
        init(_ id: UInt64) {
            self.id = id
            add(counts.nodes)
        }
        deinit { add(counts.endedNodes) }
    }
    typealias Content = Node

    static var name: StaticString { "testfs" }

    static func node(_ mount: borrowing Mount, _ volume: borrowing Volume, _ id: UInt64, _ context: inout Sleepable)
        throws(Refusal) -> NewVnode<Node> {
        if volume.isRough.load(ordering: .relaxed) && volume.draw() & 15 == 0 { pause(1, &context) }
        if volume.slot(id, &context) != .used { throw .errno(.ENOENT) }
        return NewVnode(id == rootId || id == placeId ? .directory : .file, Node(id))
    }
    static func needsLastUse(_ file: borrowing Locked<Self>) -> Bool { file.node.isDirty || file.node.isRemoved }

    static func lastUse(_ file: inout Locked<Self>, _ context: inout Sleepable) throws(Refusal) -> Fate {
        add(counts.lastUses)
        file.volume.enders.wrappingAdd(1, ordering: .relaxed)
        defer { file.volume.enders.wrappingSubtract(1, ordering: .relaxed) }
        let wait = file.volume.pause.load(ordering: .relaxed)
        if wait != 0 { pause(wait, &context) }
        if file.volume.isRough.load(ordering: .relaxed) {
            let random = file.volume.draw()
            if random & 7 == 0 { throw .lookAgain(first: .work(kind: 1, file.node.id, 0, 0, 0)) }
            if random & 63 == 1 { throw .errno(.EIO) }
            if random & 7 == 2 { pause(1, &context) }
        }
        if file.node.isRemoved {
            // Once: the number may be another file's by now.
            if !file.node.isFreed { free(&file, &context) }
            return .reclaim
        }
        file.node.isDirty = false
        return .keep
    }
    private static func free(_ file: inout Locked<Self>, _ context: inout Sleepable) {
        file.node.isFreed = true
        add(counts.freed)
        expect(file.volume.change(file.node.id, from: .removed, to: .free, &context), "a number is freed twice")
    }
    static func reclaim(_ file: inout Locked<Self>, _ context: inout Sleepable) {
        if file.node.isRemoved && !file.node.isFreed { free(&file, &context) }
    }
    static func beforeRetry(_ mount: borrowing Mount, _ volume: borrowing Volume, _ work: Retry, _ context: inout Sleepable) {
        add(counts.retries)
    }
    static func synchroniseAll(_ mount: borrowing Mount, _ volume: borrowing Volume, _ context: inout Sleepable)
        throws(Refusal) {
        expect(volume.writers.load(ordering: .relaxed) == 0 && volume.enders.load(ordering: .relaxed) == 0,
               "something is written while the mount is suspended")
    }

    static func root(_ volume: borrowing Volume) -> UInt64 { rootId }
    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _: inout Sleepable) throws(Refusal) -> UInt64 {
        throw .errno(.ENOENT)
    }
    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes {
        FileAttributes(owner: 0, group: 0, mode: 0o755, isDirectory: file.vnode.kind == .directory)
    }
    static func status(_ file: borrowing Locked<Self>, _: inout Sleepable) throws(Refusal) -> FileStatus {
        throw .errno(.EOPNOTSUPP)
    }
    static func readDirectory(_ directory: borrowing Locked<Self>, from cookie: UInt64, _ entries: inout DirectoryEntries,
                              _: inout Sleepable) throws(Refusal) -> Bool { true }
    static func read(_ file: borrowing Locked<Self>, at: UInt64, _ data: inout DataMover, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    static func statistics(_ volume: borrowing Volume, _: inout Sleepable) throws(Refusal) -> VolumeStatistics {
        throw .errno(.EOPNOTSUPP)
    }
    static func unmount(_ volume: borrowing Volume, _ context: inout Sleepable) {}
}

private func pause(_ milliseconds: UInt64, _ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000 * milliseconds, &context)
}

private func newMount(
    _ type: borrowing Ref<FileSystemType>, number: UInt64, on directory: consuming Use<Vnode>?, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    var directory: Use<Vnode>? = directory
    let mount: Mount
    do throws(Errno) {
        mount = try Mount(TestFs.self, type.share(), TestFs.Volume(), number: number)
    } catch {
        directory.take()?.end(&context)
        throw error
    }
    return try addMount(mount, on: directory.take(), &context)
}

// MARK: One after another

/// What a thread did not expect of a vnode, apart from the answers that the load gives.
private func allowed(_ refusal: Refusal) {
    switch refusal {
    case .errno(.ENOMEM): add(counts.noMemory)
    case .errno(.EBUSY): add(counts.busy)
    case .errno(.EROFS): add(counts.readOnly)
    case .errno(.ENOENT): break
    default: expect(false, "a refusal that cannot be")
    }
}

private func isDead(_ vnode: borrowing Use<Vnode>, _ context: inout Sleepable) -> Bool {
    vnode.object.withShared(TestFs.self, &context) { _, _ in false } ?? true
}

/// A file loses its name. Its last user frees it.
private func remove(_ mount: borrowing Mount, _ vnode: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Refusal) {
    try mount.withWrites(&context) { context throws(Refusal) in
        _ = vnode.object.withExclusive(TestFs.self, &context) { file, context in
            if !file.node.isRemoved && file.volume.change(file.node.id, from: .used, to: .removed, &context) {
                file.node.isRemoved = true
            }
        }
    }
}

/// A new file with the number, if it is free.
private func create(_ mount: borrowing Mount, _ id: UInt64, _ context: inout Sleepable) throws(Refusal) {
    try mount.withWrites(&context) { context throws(Refusal) in
        if !mount[volumeOf: TestFs.self].change(id, from: .free, to: .claimed, &context) { return }
        let vnode: Use<Vnode>
        do throws(Refusal) {
            vnode = try mount.make(TestFs.self, id, NewVnode(.file, TestFs.Node(id)), &context) { file, context in
                expect(file.volume.change(file.node.id, from: .claimed, to: .used, &context), "a claim is lost")
                file.node.isDirty = true
            }
        } catch {
            expect(mount[volumeOf: TestFs.self].change(id, from: .claimed, to: .free, &context), "a claim is lost")
            throw error
        }
        add(counts.made)
        vnode.end(&context)
    }
}

private struct Held: Counted, ~Copyable {
    let references = RefCount()
    let use: SpinLock<Use<Vnode>?>
    init(_ use: consuming Use<Vnode>) { self.use = SpinLock(use) }
}

private enum LetGo: ThreadBody {
    static func run(_ held: consuming Ref<Held>, _ context: inout Sleepable) {
        let use = held.object.use.withLock(&context) { use, _ in use.take() }
        use?.end(&context)
    }
}

/// The last use and what comes between its steps, one case at a time.
private func testLastUse(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) throws(Refusal) {
    let id = fileIds.lowerBound
    let lastUses = value(counts.lastUses)
    // Nothing to do: the vnode stays, and is found again.
    let first = try mount.object.vnode(id, .none, &context)
    let address = first.objectAddress
    first.end(&context)
    let again = try mount.object.vnode(id, .none, &context)
    expect(again.objectAddress == address, "a cached vnode was not found")
    expect(!mount.object.reclaim(id, &context), "a vnode in use was reclaimed")
    again.end(&context)
    expect(mount.object.reclaim(id, &context) && !mount.object.reclaim(id, &context), "a cached vnode was not reclaimed")
    expect(value(counts.lastUses) == lastUses, "a lastUse that nothing asked for")

    // Put off: who gives the last use back holds the write section, or a vnode.
    let dirty = try mount.object.vnode(id, .none, &context)
    var kept: Use<Vnode>? = dirty
    try mount.object.withWrites(&context) { context throws(Refusal) in
        let use = kept.take()!
        _ = use.object.withExclusive(TestFs.self, &context) { file, _ in file.node.isDirty = true }
        use.end(&context)
    }
    var tries = 0
    while value(counts.lastUses) == lastUses && tries < 1000 {
        pause(1, &context)
        tries += 1
    }
    expect(value(counts.lastUses) == lastUses + 1, "the vnode ender did not run a lastUse")

    // Dropped: the ender hands it on.
    let dropped = try mount.object.vnode(id, .none, &context)
    _ = dropped.object.withExclusive(TestFs.self, &context) { file, _ in file.node.isDirty = true }
    _ = consume dropped
    tries = 0
    while value(counts.lastUses) == lastUses + 1 && tries < 1000 {
        pause(1, &context)
        tries += 1
    }
    expect(value(counts.lastUses) == lastUses + 2, "a dropped use had no lastUse")

    // A new use while `lastUse` says *reclaim*: the number is free, and `make` kills the old.
    let removed = try mount.object.vnode(id, .none, &context)
    try remove(mount.object, removed, &context)
    mount.object[volumeOf: TestFs.self].pause.store(50, ordering: .relaxed)
    guard let held = Ref(Held(removed)) else { throw .errno(.ENOMEM) }
    let thread = try refusing { () throws(Errno) in
        try spawn(LetGo.self, held.share(), "let go", priority: 120, &context)
    }
    pause(10, &context)
    let old = try mount.object.vnode(id, .none, &context)
    thread.join(&context)
    mount.object[volumeOf: TestFs.self].pause.store(0, ordering: .relaxed)
    expect(!isDead(old, &context), "a vnode in use died at its lastUse")
    try create(mount.object, id, &context)
    expect(isDead(old, &context), "make did not kill the old vnode")
    let new = try mount.object.vnode(id, .none, &context)
    expect(new.objectAddress != old.objectAddress && !isDead(new, &context), "the new vnode is the old one")

    // `revoke`.
    kill(new, &context)
    expect(isDead(new, &context), "a killed vnode lives")
    let next = try mount.object.vnode(id, .none, &context)
    expect(next.objectAddress != new.objectAddress && !isDead(next, &context), "a dead vnode was found")
    // Every one, while some go.
    var seen = 0
    mount.object.forEachVnode(&context) { _, _ in seen += 1 }
    expect(seen == 1, "a walk over the vnodes missed or repeated one")
    next.end(&context)
    new.end(&context)
    old.end(&context)
}

// MARK: Everybody at once

private struct Load: Counted, ~Copyable {
    let references = RefCount()
    let mount: Ref<Mount>
    let place: Use<Vnode>
    let seeds = Atomic<UInt64>(1)
    let isOver = Atomic<Bool>(false)
    let isUnmounted = Atomic<Bool>(false)
    init(_ mount: consuming Ref<Mount>, _ place: consuming Use<Vnode>) {
        self.mount = mount
        self.place = place
    }
}

private var workerCount: Int { 7 }

private enum Worker: ThreadBody {
    static func run(_ load: consuming Ref<Load>, _ context: inout Sleepable) {
        var random = load.object.seeds.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
        while !load.object.isOver.load(ordering: .relaxed) {
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            let id = fileIds.lowerBound + (random >> 8) % UInt64(fileIds.count)
            do throws(Refusal) {
                try step(load.object, id, random, &context)
            } catch {
                allowed(error)
            }
        }
    }

    static func step(_ load: borrowing Load, _ id: UInt64, _ random: UInt64, _ context: inout Sleepable) throws(Refusal) {
        switch random & 15 {
        case 0, 1, 2:
            let vnode = try load.mount.object.vnode(id, .none, &context)
            expect(vnode.object.withShared(TestFs.self, &context) { file, _ in file.node.id == id } != false,
                   "a vnode with another's node")
            // Ended or dropped.
            if random & 16 == 0 { vnode.end(&context) }
        case 3, 4:
            // Written, and given back inside the write section.
            let vnode = try load.mount.object.vnode(id, .none, &context)
            var kept: Use<Vnode>? = vnode
            try load.mount.object.withWrites(&context) { context throws(Refusal) in
                let use = kept.take()!
                load.mount.object[volumeOf: TestFs.self].writers.wrappingAdd(1, ordering: .relaxed)
                _ = use.object.withExclusive(TestFs.self, &context) { file, _ in file.node.isDirty = true }
                load.mount.object[volumeOf: TestFs.self].writers.wrappingSubtract(1, ordering: .relaxed)
                use.end(&context)
            }
            kept.take()?.end(&context)
        case 5:
            let vnode = try load.mount.object.vnode(id, .none, &context)
            try remove(load.mount.object, vnode, &context)
            vnode.end(&context)
        case 6, 7:
            try create(load.mount.object, id, &context)
        case 8:
            if load.mount.object.reclaim(id, &context) { add(counts.reclaims) }
        case 9:
            if random & 0x70 != 0 { return }
            let vnode = try load.mount.object.vnode(id, .none, &context)
            kill(vnode, &context)
            add(counts.kills)
            expect(isDead(vnode, &context), "a killed vnode lives")
            vnode.end(&context)
        case 10:
            // As a syncer: without waiting.
            load.mount.object.forEachVnode(&context) { vnode, context in
                _ = vnode.object.tryExclusive(TestFs.self, &context) { file, _ in file.node.isDirty = true }
            }
        case 11:
            // Without waiting, for who has something else locked than the parent.
            do throws(Refusal) {
                try load.mount.object.vnode(id, .doNotWait, &context).end(&context)
            } catch {
                if error != .errno(.EWOULDBLOCK) { throw error }
            }
        case 12, 13:
            // Across the mount, as a walk.
            if let root = try crossMounts(at: load.place, &context) {
                add(counts.crossed)
                expect(root.object.id == rootId, "a crossing that did not end at the root")
                root.end(&context)
            }
        default:
            // Two held at once, and let go with one locked.
            let one = try load.mount.object.vnode(id, .none, &context)
            let two = try load.mount.object.vnode(fileIds.lowerBound, .none, &context)
            var kept: Use<Vnode>? = two
            _ = one.object.withShared(TestFs.self, &context) { _, context in kept.take()!.end(&context) }
            kept.take()?.end(&context)
            one.end(&context)
        }
    }
}

/// Makes the mount read-only and writable again, over and over.
private enum Remounter: ThreadBody {
    static func run(_ load: consuming Ref<Load>, _ context: inout Sleepable) {
        var isReadOnly = false
        while !load.object.isOver.load(ordering: .relaxed) && !load.object.isUnmounted.load(ordering: .relaxed) {
            isReadOnly.toggle()
            do throws(Errno) {
                try remountMount(load.object.mount, isReadOnly: isReadOnly, &context)
            } catch {
                expect(false, "a remount failed")
            }
            pause(2, &context)
        }
        if isReadOnly {
            do throws(Errno) { try remountMount(load.object.mount, isReadOnly: false, &context) } catch {}
        }
    }
}

private func spawnAll(_ load: borrowing Ref<Load>, _ count: Int, _ context: inout Sleepable,
                      _ then: (inout Sleepable) -> Void) throws(Errno) {
    if count == 0 { return then(&context) }
    let thread = try spawn(Worker.self, load.share(), ThreadName("vnodes", count), priority: 120, &context)
    do throws(Errno) {
        try spawnAll(load, count - 1, &context, then)
    } catch {
        load.object.isOver.store(true, ordering: .relaxed)
        thread.join(&context)
        throw error
    }
    thread.join(&context)
}

private func testLoad(_ load: borrowing Ref<Load>, _ context: inout Sleepable) throws(Errno) {
    load.object.mount.object[volumeOf: TestFs.self].isRough.store(true, ordering: .relaxed)
    var remounter: ThreadHandle? = try spawn(Remounter.self, load.share(), "remounter", priority: 120, &context)
    try spawnAll(load, workerCount, &context) { context in
        pause(300, &context)
        failAllocations(7, every: true)
        pause(200, &context)
        failAllocations(0)
        // Without force it goes only if nothing is in use, which here it mostly is.
        var isGone = false
        for _ in 0..<20 where !isGone {
            do throws(Errno) {
                try removeMount(load.object.mount, isForced: false, &context)
                isGone = true
            } catch {
                expect(error == .EBUSY, "an unmount failed with another error than EBUSY")
                pause(1, &context)
            }
        }
        if !isGone {
            failAllocations(11, every: true)
            do throws(Errno) {
                try removeMount(load.object.mount, isForced: true, &context)
            } catch {
                expect(false, "a forced unmount failed")
            }
            failAllocations(0)
        }
        load.object.isUnmounted.store(true, ordering: .relaxed)
        // They go on for a while, with dead vnodes and a mount that refuses.
        pause(50, &context)
        load.object.isOver.store(true, ordering: .relaxed)
    }
    remounter.take()?.join(&context)
}

private func testMounting(
    _ type: borrowing Ref<FileSystemType>, _ root: borrowing Ref<Mount>, _ context: inout Sleepable
) throws(Refusal) {
    let place = try root.object.vnode(placeId, .none, &context)
    let file = try root.object.vnode(fileIds.lowerBound, .none, &context)
    do throws(Errno) {
        _ = try newMount(type, number: 3, on: file.share(), &context)
        expect(false, "mounted on a file")
    } catch {
        expect(error == .ENOTDIR, "mounting on a file gave another error")
    }
    file.end(&context)
    expect(try crossMounts(at: place, &context) == nil, "crossed where nothing is mounted")
    let upper = try refusing { () throws(Errno) in try newMount(type, number: 2, on: place.share(), &context) }
    do throws(Errno) {
        _ = try newMount(type, number: 3, on: place.share(), &context)
        expect(false, "mounted twice on one directory")
    } catch {
        expect(error == .EBUSY, "mounting twice gave another error")
    }
    do throws(Errno) {
        try removeMount(root, isForced: false, &context)
        expect(false, "unmounted below a mount")
    } catch {
        expect(error == .EBUSY, "unmounting below a mount gave another error")
    }
    if let crossed = try crossMounts(at: place, &context) {
        expect(crossed.object.mount.address == upper.address, "crossed to another mount")
        do throws(Errno) {
            try removeMount(upper, isForced: false, &context)
            expect(false, "unmounted with its root in use")
        } catch {
            expect(error == .EBUSY, "unmounting a mount in use gave another error")
        }
        crossed.end(&context)
    } else {
        expect(false, "did not cross")
    }
    if let above = coveredDirectory(of: upper, &context) {
        expect(above.objectAddress == place.objectAddress, "another directory is covered")
        above.end(&context)
    } else {
        expect(false, "nothing is covered")
    }
    do throws(Errno) {
        try remountMount(upper, isReadOnly: true, &context)
        do throws(Refusal) {
            try upper.object.withWrites(&context) { _ in }
            expect(false, "a change on a read-only mount")
        } catch {
            expect(error == .errno(.EROFS), "a read-only mount gave another error")
        }
        try remountMount(upper, isReadOnly: false, &context)
        try removeMount(upper, isForced: false, &context)
    } catch {
        expect(false, "the mount could not be remounted or removed")
    }
    do throws(Errno) {
        try removeMount(upper, isForced: true, &context)
        expect(false, "unmounted twice")
    } catch {
        expect(error == .EINVAL, "unmounting twice gave another error")
    }
    expect(try crossMounts(at: place, &context) == nil, "crossed after the unmount")
    place.end(&context)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testVnodes(_ context: inout Sleepable) {
    let failures = value(counts.failures)
    var isDone = false
    do throws(Errno) {
        guard let type = Ref(FileSystemType(TestFs.self)) else { throw .ENOMEM }
        let root = try newMount(type, number: 1, on: nil, &context)
        do throws(Refusal) {
            try testLastUse(root, &context)
            try testMounting(type, root, &context)
        } catch {
            expect(false, "the single cases were refused")
        }
        report("the life of a vnode", value(counts.failures) == failures)
        let before = value(counts.failures)
        let place: Use<Vnode>
        do throws(Refusal) { place = try root.object.vnode(placeId, .none, &context) } catch { throw .ENOENT }
        let upper = try newMount(type, number: 2, on: place.share(), &context)
        // The load holds the directory, so the root filesystem stays in use.
        guard let load = Ref(Load(upper, place)) else { throw .ENOMEM }
        try testLoad(load, &context)
        _ = consume load
        finishDropped(&context)
        try removeMount(root, isForced: true, &context)
        isDone = value(counts.failures) == before
    } catch {
        log("    vnodes: error \(error.rawValue)")
    }
    finishDropped(&context)
    log("    \(value(counts.lastUses)) last uses, \(value(counts.freed)) files freed, \(value(counts.retries)) retries, \(value(counts.made)) made, \(value(counts.reclaims)) reclaimed, \(value(counts.kills)) killed, \(value(counts.crossed)) crossings")
    log("    refused: \(value(counts.busy)) busy, \(value(counts.noMemory)) without memory, \(value(counts.readOnly)) read-only")
    // The vnode ender lets go of its mount a moment after its last vnode.
    var tries = 0
    while value(counts.endedVolumes) != value(counts.volumes) && tries < 1000 {
        pause(1, &context)
        tries += 1
    }
    let isAllGone = value(counts.nodes) == value(counts.endedNodes) && value(counts.volumes) == value(counts.endedVolumes)
    if !isAllGone {
        log("    \(value(counts.nodes)) nodes, \(value(counts.endedNodes)) ended; \(value(counts.volumes)) volumes, \(value(counts.endedVolumes)) ended")
    }
    report("vnodes and mounts under load", isDone && isAllGone && value(counts.failures) == failures)
}
