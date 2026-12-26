// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// `fork` (docs/lld/address-spaces.md, Fork). The child's map is made while the parent's is
// held exclusively, so no fault of the parent runs meanwhile. The child's page tables begin
// empty: its first accesses fault.

/// What `fork` reads of one entry of the parent.
private struct Parent: BitwiseCopyable {
    let pages: PageSpan
    let kind: AreaKind
    let inheritance: Inheritance
}

extension ProgramSpace where Self: ~Copyable {
    /// A map for a child of this space, by the entries' inheritance. The parent's entries
    /// that the child copies need a copy from now on too, and are written by neither. `ENOMEM`,
    /// and the parent's memory reads as before.
    public borrowing func forkMap(_ context: inout Sleepable) throws(Errno) -> ProgramMap<World> {
        /// What was restricted, and is not yet shot down.
        var low = UInt64.max, high: UInt64 = 0
        var child: ProgramMap<World>? = nil
        var failure: Errno? = nil
        withExclusive(&context) { parent, context in
            var new = ProgramMap(world, parent.layout, parent.limits)
            new.adopt(parent)
            var cursor = parent.layout.first
            while cursor < parent.layout.end {
                let found = parent.areas.withEntry(atOrAfter: cursor) { pages, area in
                    Parent(pages: pages, kind: area.kind, inheritance: area.inheritance)
                }
                guard let entry = found else { break }
                cursor = entry.pages.end
                do throws(Errno) {
                    try copy(entry, from: &parent, into: &new, &low, &high, &context)
                } catch {
                    failure = error
                    break
                }
            }
            // Before the map is given back: else a thread on another CPU could still write
            // through a translation that says it may, after the child is there to read.
            if low < high && world.forkShootDown() == .beforeUnlock {
                world.shootDown(low, pages: high - low, of: tables, &context)
            }
            child = consume new
        }
        if low < high && world.forkShootDown() == .afterUnlock {
            world.shootDown(low, pages: high - low, of: tables, &context)
        }
        var made = child.take()!
        if let failure {
            made.endAll(&context)
            throw failure
        }
        return made
    }

    private borrowing func copy(
        _ entry: Parent, from parent: inout ProgramMap<World>, into child: inout ProgramMap<World>,
        _ low: inout UInt64, _ high: inout UInt64, _ context: inout Sleepable
    ) throws(Errno) {
        var spares = try SpareNodes<MapArea<World>>(1)
        let pages = entry.pages
        var inheritance = entry.inheritance
        // A guard or a gap is in the child or not: it has nothing to share or to zero.
        if (entry.kind == .guardPages || entry.kind == .stackGap) && inheritance != .none { inheritance = .copy }
        var new: MapArea<World>? = nil
        _ = try parent.areas.updateEntry(at: pages.first) { pages, area throws(Errno) in
            switch inheritance {
            case .none: return
            case .zero:
                new = MapArea(world, area.kind == .stack ? .stack : .privateMemory, area.protection,
                              maximum: area.maximum, .zero)
            case .share:
                if !area.hasObject {
                    let object = try world.makeObject(pages: pages.count)
                    area.setObject(object, offset: 0)
                    area.needsCopy = false
                } else if area.needsCopy {
                    // What the two are to share is what the parent reads now, and may write.
                    let shadow = try world.makeShadow(
                        of: area.shareUse(), offset: area.offset, pages: pages.count, &context)
                    let old = area.takeUse()!
                    area.setObject(shadow, offset: 0)
                    area.needsCopy = false
                    world.end(old, &context)
                    world.shortenChain(behind: area.shareUse(), &context)
                }
                seenByOthers(area.object, &context)
                new = area.copy()
            case .copy:
                if entry.kind == .guardPages || entry.kind == .stackGap {
                    new = area.copy()
                    return
                }
                if area.kind == .sharedMemory { area.kind = .privateMemory }
                // Without an object there is nothing yet, and the child begins with zeros too.
                if area.hasObject {
                    area.needsCopy = true
                    seenByOthers(area.object, &context)
                    if area.protection.contains(.write) {
                        world.restrict(tables, pages, to: area.protection.intersection(.read.union(.execute)).union(.read),
                                       shooting: false, &context)
                        low = min(low, pages.first)
                        high = max(high, pages.end)
                    }
                }
                new = area.copy()
            }
        }
        if let new = new.take() { child.insert(new, at: pages, &spares) }
    }

    /// Two entries name the object from here on: its pages are no longer one view's, and who
    /// replaces one of them takes all mappings of the old one away.
    private borrowing func seenByOthers(_ object: ObjectRef, _ context: inout Sleepable) {
        if !world.forkClearsSoleView() { return }
        world[object].withLock(&context) { state, _ in
            if state.kind == .anonymous { state.setSoleView(false) }
        }
    }
}

extension ProgramMap {
    /// What a child has of its parent's map apart from the entries.
    mutating func adopt(_ parent: borrowing ProgramMap) {
        mainStack = parent.mainStack
        anonymousHint = parent.anonymousHint
        dataStart = parent.dataStart
        dataPages = parent.dataPages
    }

    /// Ends a map that no space ever had. Where no spin lock is held.
    mutating func endAll(_ context: inout Sleepable) where W: FaultWorld {
        var cursor = layout.first
        while cursor < layout.end {
            var use: W.ObjectUse? = nil
            let next = areas.updateEntry(atOrAfter: cursor) { pages, area in
                use = area.takeUse()
                return pages.end
            }
            if let use = use.take() { world.end(use, &context) }
            guard let next else { return }
            cursor = next
        }
    }
}
