// SPDX-License-Identifier: BSD-2-Clause
//
// What faults, `fork` and holding need of the checker's world, and an address space for
// them: a map and its lock over the tables of CheckedSpaces.swift. A model has both objects
// and spaces.
//
// The planted bugs that are here are the steps that `FaultWorld`, `SpaceWorld` and
// `ObjectWorld` let a model replace. Every other step is the kernel's.
import Check
import Arch
@testable import Core
import KernelFoundation
import Maps

/// Writer: bit 0. Readers: the next 15. Above, what the writers have been, so that the state
/// of an execution tells what may be in the map.
private let writerBit: UInt64 = 1
private let oneReader: UInt64 = 2
private let holders: UInt64 = 0xffff

public final class CheckedSpace: ProgramSpace {
    public let world: CheckedWorld
    public let tables: SpaceRef
    private let lock: Check.Atomic<UInt64>
    /// Apart, so that the last check can leave it behind without its entries' uses ending.
    private let map: UnsafeMutablePointer<ProgramMap<CheckedWorld>>

    /// In the setup closure. `tables` is from `addSpace`. The map is of the model's two pages,
    /// and empty.
    public init(_ world: CheckedWorld, _ tables: SpaceRef) {
        self.world = world
        self.tables = tables
        lock = world.model.atomic("map of space \(tables.rawValue)", 0)
        map = .allocate(capacity: 1)
        map.initialize(to: ProgramMap(world, MapLayout(first: 0, end: UInt64(checkedSpacePages), text: 0, heapEnd: 0)))
        world.model.atDrop { [self] in drop() }
    }

    private func drop() {
        var page: UInt64 = 0
        while page < UInt64(checkedSpacePages) {
            _ = map.pointee.areas.updateEntry(atOrAfter: page) { [unowned world] pages, area in
                // No step: the word goes, and the use stays counted.
                if let use = area.takeUse() { _ = world.keep(use) }
                return pages.end
            }
            page += 1
        }
        map.deinitialize(count: 1)
        map.deallocate()
    }

    /// In the setup closure: an entry at one page. `object` counts the use that this is.
    public func addArea(
        _ page: UInt64, _ object: ObjectRef?, offset: UInt64 = 0, _ protection: Protection = .read.union(.write),
        needsCopy: Bool = false, isShared: Bool = false, inheritance: Inheritance? = nil
    ) {
        var area = MapArea(world, isShared ? .sharedMemory : .privateMemory, protection, maximum: .all,
                           inheritance ?? (isShared ? .share : .copy), needsCopy: needsCopy)
        if let object { area.setObject(world.takeBack(object.rawValue), offset: offset) }
        do throws(Errno) {
            var spares = try SpareNodes<MapArea<CheckedWorld>>(1)
            map.pointee.insert(area, at: PageSpan(first: page, count: 1), &spares)
        } catch {
            fatalError("no memory for a model's map")
        }
    }

    /// A map that `forkMap` made becomes this space's.
    public func take(_ new: consuming ProgramMap<CheckedWorld>, _ context: inout Sleepable) {
        var new: ProgramMap<CheckedWorld>? = new
        withExclusive(&context) { map, _ in map = new.take()! }
    }

    public func withShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing ProgramMap<CheckedWorld>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        while true {
            let old = lock.load(ordering: .acquiring)
            if old & writerBit != 0 {
                lock.wait(ordering: .acquiring) { $0 & writerBit == 0 }
                continue
            }
            if lock.compareExchange(expected: old, desired: old + oneReader, successOrdering: .acquiring,
                                    failureOrdering: .relaxed).exchanged {
                break
            }
        }
        let thread = world.model.currentThread()
        world.shared[thread] = { [unowned self] in _ = lock.wrappingSubtract(oneReader, ordering: .releasing) }
        defer { world.shared.removeValue(forKey: thread)?() }
        return try body(map.pointee, &context)
    }

    public func withExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout ProgramMap<CheckedWorld>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        var old = lock.load(ordering: .relaxed)
        while true {
            if old & holders != 0 {
                old = lock.wait(ordering: .acquiring) { $0 & holders == 0 }
            }
            let (exchanged, found) = lock.compareExchange(
                expected: old, desired: old | writerBit, successOrdering: .acquiring, failureOrdering: .relaxed)
            if exchanged { break }
            old = found
        }
        let history = (old >> 16) &* 31 &+ UInt64(world.model.currentThread() + 1)
        defer { lock.store(history << 16, ordering: .releasing) }
        return try body(&map.pointee, &context)
    }
}

extension CheckedWorld: FaultWorld {
    public func forgetFetchable(_ frame: UInt32) {}
    public func write(_ bytes: RawSpan, toFrame frame: UInt32, at offset: Int) {
        write(frame, UInt64(bytes.unsafeLoad(fromByteOffset: 0, as: UInt8.self)))
    }
    public func waitForMemory(_ waits: inout UInt64, _ context: inout Sleepable) -> Bool { false }

    public func looksAgain() -> Bool { !model.mutated("no second look") }
    public func keepsClaimToEnter() -> Bool { !model.mutated("the claim given up before the entry") }
    public func removesOtherMappings(soleView: Bool) -> Bool {
        if model.mutated("the old mappings are left") || model.mutated("removed before the claim") { return false }
        return !soleView
    }
    public func reusesOnlyOneUse() -> Bool { !model.mutated("written in place though others have it") }
    public func beforeWalk(_ context: inout Sleepable) {
        // Planted: the map is given back before the walk and the entry.
        if model.mutated("the map given back before the walk") { shared.removeValue(forKey: model.currentThread())?() }
        // Planted: the mappings of the page that a write is to replace go before anything
        // keeps a new one from being made.
        if model.mutated("removed before the claim"), let frame = removedEarly.removeValue(forKey: model.currentThread()) {
            removeAllMappings(frame, &context)
        }
    }
    public func holdsFrames() -> Bool { !model.mutated("a fault takes no hold") }
    public func forkShootDown() -> ForkShootDown {
        if model.mutated("no shoot-down at fork") { return .never }
        if model.mutated("shot down after the map is given back") { return .afterUnlock }
        return .beforeUnlock
    }
    public func forkClearsSoleView() -> Bool { !model.mutated("fork leaves the sole view") }
    public func holdsPassedObjects() -> Bool { !model.mutated("passed objects are not held") }
    public func shootsDownBeforeReplacing() -> Bool { !model.mutated("the new entry before the old is shot down") }
}
