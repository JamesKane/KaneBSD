// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation

// The CPUs' caches, after Bonwick and Adams (2001): two magazines for each CPU and zone,
// and the steps of the table in docs/lld/kernel-memory.md, Zones.
//
// What a CPU keeps is used only with interrupts masked. Nothing that was read is used
// again after they have been on.

/// What one CPU keeps of one zone.
public struct CpuCache<W: World>: ~Copyable {
    public let loaded: W.Plain
    public let previous: W.Plain
    let allocations: W.Plain
    let frees: W.Plain
    let failures: W.Plain

    public init(_ world: W) {
        loaded = world.makePlain("loaded", 0)
        previous = world.makePlain("previous", 0)
        allocations = world.makePlain("cpu allocations", 0)
        frees = world.makePlain("cpu frees", 0)
        failures = world.makePlain("cpu failures", 0)
    }
}

/// What a zone has done and holds. Exact only while nobody uses it.
public struct ZoneCounts: Equatable, Sendable {
    public var allocations: UInt64 = 0
    public var frees: UInt64 = 0
    public var failures: UInt64 = 0
    public var slabs: UInt64 = 0
    /// Items that are not in their slab: what callers have, and `cached`.
    public var used: UInt64 = 0
    /// Items in magazines.
    public var cached: UInt64 = 0
}

extension Magazine {
    // Word 0 is the count, the items follow, and the last word links the zone's lists.
    private static var link: Int { capacity + 1 }

    func count<W: MemoryWorld>(_ world: W) -> Int { Int(truncatingIfNeeded: world.load(self, 0)) }

    /// There is one.
    func pop<W: MemoryWorld>(_ world: W) -> UInt64 {
        let count = count(world)
        let item = world.load(self, count)
        world.store(self, 0, UInt64(count - 1))
        return item
    }

    /// There is room.
    func push<W: MemoryWorld>(_ world: W, _ item: UInt64) {
        let count = count(world)
        world.store(self, count + 1, item)
        world.store(self, 0, UInt64(count + 1))
    }

    static func pop<W: MemoryWorld>(_ world: W, from list: borrowing W.Plain) -> Magazine {
        let first = Magazine(list.load())
        if first != .none { list.store(world.load(first, link)) }
        return first
    }

    func push<W: MemoryWorld>(_ world: W, onto list: borrowing W.Plain) {
        world.store(self, Self.link, list.load())
        list.store(rawValue)
    }
}

extension ZoneCore {
    /// An item of `asked` bytes, at most the zone's size. 0 when there is no memory, or the
    /// allocation is made to fail. Never waits.
    public func allocate<S: ZoneStore>(_ world: W, _ store: S, asked: Int) -> UInt64 where S.World == W {
        let item = store.isRefused() ? 0 : take(world, store)
        guard item != 0 else {
            countFailure(world, store)
            return 0
        }
        if checks {
            if !store.isWritten(item, 0..<shape.stride, ItemFill.free) { store.fault(.usedAfterFree, item, name, id) }
            store.write(item, 0..<asked, ItemFill.fresh)
            store.write(item, asked..<shape.stride, ItemFill.tail)
        }
        return item
    }

    private func take<S: ZoneStore>(_ world: W, _ store: S) -> UInt64 where S.World == W {
        while true {
            let item: UInt64 = world.masked { masked in
                let cpu = world.cpu(&masked)
                // Sound: only used below, while interrupts are masked.
                let cache = unsafe store.cache(cpu, id)
                var item: UInt64 = 0
                // Sound: a cache stays, and is this CPU's while interrupts are masked.
                if let cache = unsafe cache, capacity > 0 { item = unsafe fromMagazines(world, cache) }
                if item == 0 {
                    item = world.withLock(lock, &masked) { _ in
                        // Sound: the same.
                        if let cache = unsafe cache, capacity > 0 {
                            let next = Magazine.pop(world, from: full)
                            if next != .none {
                                fullCount.store(fullCount.load() - 1)
                                // Sound: the same.
                                let old = Magazine(unsafe cache.pointee.previous.load())
                                if old != .none { old.push(world, onto: empty) }
                                // Sound: the same.
                                unsafe cache.pointee.previous.store(cache.pointee.loaded.load())
                                // Sound: the same.
                                unsafe cache.pointee.loaded.store(next.rawValue)
                                return next.pop(world)
                            }
                        }
                        return takeFromSlab(store)
                    }
                }
                if item != 0 {
                    // Sound: the same.
                    if let cache = unsafe cache {
                        // Sound: the same.
                        unsafe cache.pointee.allocations.store(cache.pointee.allocations.load() + 1)
                    } else {
                        world.withLock(lock, &masked) { _ in allocations.store(allocations.load() + 1) }
                    }
                }
                return item
            }
            if item != 0 { return item }

            // No item anywhere: a new slab, and begin again.
            guard let slab = store.makeSlab(id, shape) else { return 0 }
            prepare(store, slab)
            world.masked { masked in world.withLock(lock, &masked) { _ in add(store, slab) } }
        }
    }

    /// Steps 1 and 2. 0 when both magazines are empty or missing.
    @unsafe private func fromMagazines(_ world: W, _ cache: UnsafeMutablePointer<CpuCache<W>>) -> UInt64 {
        // Sound: the caller's cache, with interrupts masked.
        let loaded = Magazine(unsafe cache.pointee.loaded.load())
        if loaded != .none, loaded.count(world) > 0 { return loaded.pop(world) }
        // Sound: the same.
        let previous = Magazine(unsafe cache.pointee.previous.load())
        guard previous != .none, previous.count(world) > 0 else { return 0 }
        // Sound: the same.
        unsafe cache.pointee.loaded.store(previous.rawValue)
        // Sound: the same.
        unsafe cache.pointee.previous.store(loaded.rawValue)
        return previous.pop(world)
    }

    /// Gives back an item that `allocate` returned for `asked` bytes.
    public func free<S: ZoneStore>(_ world: W, _ store: S, _ item: UInt64, asked: Int) where S.World == W {
        guard owns(store, item) else { return store.fault(.notOfZone, item, name, id) }
        if checks {
            // In a slab the first word is a link, so it does not count, unless it is all there is.
            if store.isWritten(item, (shape.stride > 4 ? 4 : 0)..<shape.stride, ItemFill.free) { return store.fault(.freedTwice, item, name, id) }
            if !store.isWritten(item, asked..<shape.stride, ItemFill.tail) { return store.fault(.overrun, item, name, id) }
            store.write(item, 0..<shape.stride, ItemFill.free)
        }
        while true {
            var ended = Self.none
            let isDone: Bool = world.masked { masked in
                let cpu = world.cpu(&masked)
                // Sound: only used below, while interrupts are masked.
                let cache = unsafe store.cache(cpu, id)
                var isDone = false
                // Sound: a cache stays, and is this CPU's while interrupts are masked.
                if let cache = unsafe cache, capacity > 0 {
                    // Sound: the same.
                    isDone = unsafe intoMagazines(world, cache, item)
                    if !isDone {
                        isDone = world.withLock(lock, &masked) { _ in
                            // Sound: the same.
                            unsafe exchangeFull(world, store, cache, item, &ended)
                        }
                    }
                } else {
                    world.withLock(lock, &masked) { _ in putIntoSlab(store, item, &ended) }
                    isDone = true
                }
                // Sound: the same.
                if isDone, let cache = unsafe cache {
                    // Sound: the same.
                    unsafe cache.pointee.frees.store(cache.pointee.frees.load() + 1)
                } else if isDone {
                    world.withLock(lock, &masked) { _ in frees.store(frees.load() + 1) }
                }
                return isDone
            }
            end(store, ended)
            if isDone { return }

            // No empty magazine: make one with interrupts on, and begin again.
            guard let magazine = store.makeMagazine() else { break }
            world.store(magazine, 0, 0)
            world.masked { masked in world.withLock(lock, &masked) { _ in magazine.push(world, onto: empty) } }
        }
        // No memory for a magazine: the item goes into its slab.
        var ended = Self.none
        world.masked { masked in
            let cpu = world.cpu(&masked)
            world.withLock(lock, &masked) { _ in
                putIntoSlab(store, item, &ended)
                // Sound: this CPU's, while interrupts are masked.
                if let cache = unsafe store.cache(cpu, id) {
                    // Sound: the same.
                    unsafe cache.pointee.frees.store(cache.pointee.frees.load() + 1)
                } else {
                    frees.store(frees.load() + 1)
                }
            }
        }
        end(store, ended)
    }

    /// Steps 1 and 2. False when both magazines are full or missing.
    @unsafe private func intoMagazines(_ world: W, _ cache: UnsafeMutablePointer<CpuCache<W>>, _ item: UInt64) -> Bool {
        // Sound: the caller's cache, with interrupts masked.
        let loaded = Magazine(unsafe cache.pointee.loaded.load())
        if loaded != .none, loaded.count(world) < capacity {
            loaded.push(world, item)
            return true
        }
        // Sound: the same.
        let previous = Magazine(unsafe cache.pointee.previous.load())
        guard previous != .none, previous.count(world) < capacity else { return false }
        // Sound: the same.
        unsafe cache.pointee.loaded.store(previous.rawValue)
        // Sound: the same.
        unsafe cache.pointee.previous.store(loaded.rawValue)
        previous.push(world, item)
        return true
    }

    /// Step 3, under the lock, when both magazines are full or missing. False when an empty
    /// one is needed and there is none.
    @unsafe private func exchangeFull<S: ZoneStore>(
        _ world: W, _ store: S, _ cache: UnsafeMutablePointer<CpuCache<W>>, _ item: UInt64, _ ended: inout UInt32
    ) -> Bool where S.World == W {
        // Sound: the caller's cache, with interrupts masked.
        let previous = Magazine(unsafe cache.pointee.previous.load())
        var next: Magazine
        if previous != .none, fullCount.load() >= 2 * UInt64(store.cachedCpus) {
            // The zone keeps enough full ones: this one's items go back to the slabs.
            while previous.count(world) > 0 { putIntoSlab(store, previous.pop(world), &ended) }
            next = previous
        } else {
            next = Magazine.pop(world, from: empty)
            if next == .none { return false }
            if previous != .none {
                previous.push(world, onto: full)
                fullCount.store(fullCount.load() + 1)
            }
        }
        // Sound: the same.
        unsafe cache.pointee.previous.store(cache.pointee.loaded.load())
        // Sound: the same.
        unsafe cache.pointee.loaded.store(next.rawValue)
        next.push(world, item)
        return true
    }

    private func countFailure<S: ZoneStore>(_ world: W, _ store: S) where S.World == W {
        world.masked { masked in
            // Sound: this CPU's cache, while interrupts are masked.
            if let cache = unsafe store.cache(world.cpu(&masked), id) {
                // Sound: the same.
                unsafe cache.pointee.failures.store(cache.pointee.failures.load() + 1)
            } else {
                world.withLock(lock, &masked) { _ in failures.store(failures.load() + 1) }
            }
        }
    }

    public func counts<S: ZoneStore>(_ world: W, _ store: S) -> ZoneCounts where S.World == W {
        var counts = ZoneCounts()
        world.masked { masked in
            world.withLock(lock, &masked) { _ in counts = shared() }
        }
        addCaches(world, store, &counts)
        return counts
    }

    /// The same without the lock, for the debugger: a CPU that is stopped may hold it. The
    /// numbers may be inexact.
    func countsWithoutLock<S: ZoneStore>(_ world: W, _ store: S) -> ZoneCounts where S.World == W {
        var counts = shared()
        addCaches(world, store, &counts)
        return counts
    }

    private func shared() -> ZoneCounts {
        var counts = ZoneCounts()
        counts.allocations = allocations.load()
        counts.frees = frees.load()
        counts.failures = failures.load()
        counts.slabs = slabs.load()
        counts.used = used.load()
        counts.cached = fullCount.load() * UInt64(capacity)
        return counts
    }

    private func addCaches<S: ZoneStore>(_ world: W, _ store: S, _ counts: inout ZoneCounts) where S.World == W {
        for cpu in 0..<CpuSet.capacity {
            // Sound: a cache stays. Its words are read while nobody uses the zone.
            guard let cache = unsafe store.cache(cpu, id) else { continue }
            // Sound: the same.
            counts.allocations += unsafe cache.pointee.allocations.load()
            // Sound: the same.
            counts.frees += unsafe cache.pointee.frees.load()
            // Sound: the same.
            counts.failures += unsafe cache.pointee.failures.load()
            // Sound: the same.
            let loaded = Magazine(unsafe cache.pointee.loaded.load())
            // Sound: the same.
            let previous = Magazine(unsafe cache.pointee.previous.load())
            if loaded != .none { counts.cached += UInt64(loaded.count(world)) }
            if previous != .none { counts.cached += UInt64(previous.count(world)) }
        }
    }
}
