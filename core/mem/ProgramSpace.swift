// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// What is done with an address space: its map and its page tables together
// (docs/lld/address-spaces.md, Removing a range, Locks). It races, so it is written against
// a world. The kernel's space is `AddressSpace`; the host's tests and the checker have theirs.

/// When `fork` shoots the parent's pages down. Only `.beforeUnlock` is right.
public enum ForkShootDown: Sendable { case beforeUnlock, afterUnlock, never }

/// What faults, `fork` and holding need of their world, over objects and page tables.
///
/// The requirements with a default are the kernel's steps. A model replaces one to see that
/// it is needed.
public protocol FaultWorld: ObjectWorld, SpaceWorld {
    /// The instruction cache no longer agrees with the frame, which is written through the
    /// kernel's mapping. Under the lock of the frame's list of mappings.
    func forgetFetchable(_ frame: UInt32)
    /// Writes into a frame that is held, through the kernel's mapping of it.
    func write(_ bytes: RawSpan, toFrame frame: UInt32, at offset: Int)
    /// There was no memory and nothing is held: waits a moment for some. `waits` counts the
    /// calls of one operation, from 0. False: give up.
    func waitForMemory(_ waits: inout UInt64, _ context: inout Sleepable) -> Bool

    /// A page from below is entered in two steps, with a second look between them.
    func looksAgain() -> Bool
    /// The claim on the first object's slot is kept until a page from below is entered.
    func keepsClaimToEnter() -> Bool
    /// Before a write fault copies the page `frame` from below, whose new top object only
    /// this entry sees or not: whether its mappings are to be taken away.
    func removesOtherMappings(soleView: Bool) -> Bool
    /// Step 2 of a fault writes an object in place only if it has one use.
    func reusesOnlyOneUse() -> Bool
    /// Called before the walk of a fault. Nothing is done here.
    func beforeWalk(_ context: inout Sleepable)
    /// A held frame counts the hold.
    func holdsFrames() -> Bool
    func forkShootDown() -> ForkShootDown
    /// `fork` marks an object that two entries are to name as seen by others.
    func forkClearsSoleView() -> Bool
}

extension FaultWorld {
    @inline(__always) public func looksAgain() -> Bool { true }
    @inline(__always) public func keepsClaimToEnter() -> Bool { true }
    @inline(__always) public func removesOtherMappings(soleView: Bool) -> Bool { !soleView }
    @inline(__always) public func reusesOnlyOneUse() -> Bool { true }
    @inline(__always) public func beforeWalk(_ context: inout Sleepable) {}
    @inline(__always) public func holdsFrames() -> Bool { true }
    @inline(__always) public func forkShootDown() -> ForkShootDown { .beforeUnlock }
    @inline(__always) public func forkClearsSoleView() -> Bool { true }

    public func wrote<C: Context & ~Copyable>(_ frame: UInt32, _ context: inout C) {
        withMappingList(frame, &context) { _ in forgetFetchable(frame) }
    }

    /// Lets a hold of a frame go. The last one of a frame that no object has frees it.
    public func releaseHeld<C: Context & ~Copyable>(_ frame: UInt32, written: Bool, _ context: inout C) {
        if written { wrote(frame, &context) }
        if !holdsFrames() { return }
        if withMappingList(frame, &context, { _ in dropHold(frame) }) { freeHeldFrame(frame) }
    }

    /// Ends a use. Where no spin lock is held.
    public func end(_ use: consuming ObjectUse, _ context: inout Sleepable) {
        if let object = endUnlessLast(use) { end(lastUseOf: object, &context) }
    }
}

/// An address space: a map under a lock that sleeps, and page tables.
public protocol ProgramSpace: ~Copyable {
    associatedtype World: FaultWorld
    var world: World { get }
    /// The page tables, as the records of mappings name them.
    var tables: SpaceRef { get }
    borrowing func withShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing ProgramMap<World>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R
    borrowing func withExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout ProgramMap<World>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R
}

extension ProgramSpace where Self: ~Copyable {
    // MARK: Mapping

    /// Makes a mapping and returns its address. `EINVAL`, `EACCES`, `ENOMEM`, and nothing is
    /// changed.
    public borrowing func map(_ request: consuming MapRequest<World>, _ context: inout Sleepable) throws(Errno) -> UInt64 {
        var spares = try SpareNodes<MapArea<World>>(3)
        var second = try SpareNodes<MapArea<World>>(1)
        var removed = RemovedEntries<MapArea<World>>()
        var request: MapRequest<World>? = request
        var at: UInt64 = 0
        try withExclusive(&context) { map, context throws(Errno) in
            var mine = request.take()!
            try map.check(mine)
            let range = try map.find(mine)
            // The cut takes two spares at most, which leaves one for the entry.
            if case .fixed = mine.place {
                map.cut(range, &spares, into: &removed)
                world.clear(tables, range, &context)
            }
            map.place(&mine, at: range, &spares, &second)
            at = range.first << 12
        }
        end(&removed, &context)
        return at
    }

    // MARK: Removing a range

    /// Takes away what is in the range (Removing a range). `EINVAL`, `ENOMEM`.
    public borrowing func unmap(_ range: PageSpan, _ context: inout Sleepable) throws(Errno) {
        var spares = try SpareNodes<MapArea<World>>(2)
        var removed = RemovedEntries<MapArea<World>>()
        try withExclusive(&context) { map, context throws(Errno) in
            let range = try map.checked(range)
            map.cut(range, &spares, into: &removed)
            world.clear(tables, range, &context)
        }
        end(&removed, &context)
    }

    /// Steps 4 and 5, with the map given back.
    private borrowing func end(_ removed: inout RemovedEntries<MapArea<World>>, _ context: inout Sleepable) {
        while let gone = removed.popFirst() {
            let count = gone.pages.count
            var area = gone.entry
            let offset = area.offset
            guard let use = area.takeUse() else { continue }
            let object = world.object(use)
            // Another entry still names it, and nobody sees its pages through that one.
            let isHidden = world[object].withLock(&context) { state, spinning in
                state.isSoleView && !world.hasOneUse(object, &spinning)
            }
            if isHidden { world.takeOut(object, offset..<offset + count, &context) }
            world.end(use, &context)
        }
    }

    // MARK: Changing

    /// `mprotect`: the entries of the range get this protection, and `maximum` if one is
    /// given. `EACCES` when an entry's maximum does not allow it, and nothing is changed.
    /// Guards stay as they are. `EINVAL`, `ENOMEM`.
    public borrowing func protect(
        _ range: PageSpan, _ protection: Protection, maximum: Protection? = nil, _ context: inout Sleepable
    ) throws(Errno) {
        var spares = try SpareNodes<MapArea<World>>(2)
        try withExclusive(&context) { map, context throws(Errno) in
            let range = try map.checked(range)
            var isAllowed = maximum?.contains(protection) ?? true
            map.areas.forEach(in: range) { _, area in
                if area.kind == .guardPages { return }
                if !area.maximum.contains(protection) { isAllowed = false }
                if let maximum, !area.maximum.contains(maximum) { isAllowed = false }
            }
            if !isAllowed { throw .EACCES }
            var isLess = false
            var joined = JoinedEntries<MapArea<World>>()
            map.areas.changeEntries(in: range, &spares, joined: &joined) { _, area in
                if area.kind == .guardPages { return }
                if area.kind != .stackGap && !protection.contains(area.protection) { isLess = true }
                area.protection = protection
                if let maximum { area.maximum = maximum }
            }
            // What is added, the next fault does.
            if isLess { world.restrict(tables, range, to: protection, &context) }
        }
    }

    /// `minherit`. A guard is never zeroed for a child. `EINVAL`, `ENOMEM`.
    public borrowing func setInheritance(
        _ range: PageSpan, _ inheritance: Inheritance, _ context: inout Sleepable
    ) throws(Errno) {
        var spares = try SpareNodes<MapArea<World>>(2)
        try withExclusive(&context) { map, _ throws(Errno) in
            let range = try map.checked(range)
            var joined = JoinedEntries<MapArea<World>>()
            map.areas.changeEntries(in: range, &spares, joined: &joined) { _, area in
                if area.kind == .guardPages || area.kind == .stackGap, inheritance == .zero { return }
                area.inheritance = inheritance
            }
        }
    }

    /// `madvise(MADV_FREE)`: pages of private anonymous memory that only this map sees may be
    /// thrown away, and read as zeros afterwards. Anything else stays. `EINVAL`.
    public borrowing func free(_ range: PageSpan, _ context: inout Sleepable) throws(Errno) {
        try withShared(&context) { map, context throws(Errno) in
            let range = try map.checked(range)
            map.areas.forEach(in: range) { pages, area in
                if area.kind != .privateMemory && area.kind != .stack || area.needsCopy || !area.hasObject { return }
                let object = area.object
                let isHidden = world[object].withLock(&context) { state, _ in
                    state.kind == .anonymous && state.isSoleView && !state.hasBacking
                }
                if !isHidden { return }
                let first = max(pages.first, range.first), end = min(pages.end, range.end)
                let from = area.offset + (first - pages.first)
                world.takeOut(object, from..<from + (end - first), &context)
            }
        }
    }

    /// The process's `RLIMIT_STACK` and `RLIMIT_AS`, in pages, from now on. What is mapped
    /// stays.
    public borrowing func setLimits(stack: UInt64, addressSpace: UInt64, _ context: inout Sleepable) {
        withExclusive(&context) { map, _ in
            map.limits.stack = stack
            map.limits.addressSpace = addressSpace
        }
    }

    /// The bytes of everything that is mapped but guards and gaps.
    public borrowing func mappedBytes(_ context: inout Sleepable) -> UInt64 {
        withShared(&context) { map, _ in map.size << 12 }
    }

    // MARK: Asking and the data segment

    /// Whether every page of the range has an entry. A guard is one.
    public borrowing func isAllMapped(_ range: PageSpan, _ context: inout Sleepable) -> Bool {
        withShared(&context) { map, _ in
            var next = range.first
            map.areas.forEach(in: range) { pages, _ in
                if pages.first <= next { next = pages.end }
            }
            return next >= range.end
        }
    }

    /// Whether the page is mapped, and then whether its object, or one behind it, has it in
    /// memory: `mincore`.
    public borrowing func residency(of page: UInt64, _ context: inout Sleepable) -> Bool? {
        withShared(&context) { map, context -> Bool? in
            let found = map.areas.withEntry(at: page) { pages, area -> (ObjectRef, UInt64) in
                (area.hasObject ? area.object : .none, area.offset + (page - pages.first))
            }
            guard var (object, index) = found else { return nil }
            while object != .none {
                let (isThere, backing, offset) = world[object].withLock(&context) { state, _ in
                    (index < state.pages && state.slot(index) != .empty, state.backingObject, state.offset)
                }
                if isThere { return true }
                index += offset
                object = backing
            }
            return false
        }
    }

    /// Where the program's data segment begins, as `execve` found it, with `pages` of it.
    public borrowing func setDataSegment(start: UInt64, pages: UInt64, _ context: inout Sleepable) {
        withExclusive(&context) { map, _ in
            map.dataStart = start
            map.dataPages = pages
        }
    }

    /// `break`: the data segment ends at `address`, rounded up, and the address of its end is
    /// returned. One below the segment's start changes nothing. It grows to `dataLimit` bytes
    /// at most. `ENOMEM`, also for a program without a data segment.
    public borrowing func moveBreak(
        to address: UInt64, dataLimit: UInt64, _ context: inout Sleepable
    ) throws(Errno) -> UInt64 {
        var spares = try SpareNodes<MapArea<World>>(3)
        var second = try SpareNodes<MapArea<World>>(1)
        var removed = RemovedEntries<MapArea<World>>()
        var new: UInt64 = 0
        try withExclusive(&context) { map, context throws(Errno) in
            let start = map.dataStart
            if start == 0 { throw .ENOMEM }
            let old = start + map.dataPages
            new = address >> 12 + (address & 4095 != 0 ? 1 : 0)
            if new < start {
                new = old
                return
            }
            if new > old {
                if (new - start) > dataLimit >> 12 { throw .ENOMEM }
                var request = MapRequest<World>(
                    .exclusive(old), pages: new - old, Protection.read.union(.write))
                try map.check(request)
                let range = try map.find(request)
                map.place(&request, at: range, &spares, &second)
            } else if new < old {
                let range = PageSpan(first: new, end: old)
                map.cut(range, &spares, into: &removed)
                world.clear(tables, range, &context)
            }
            map.dataPages = new - start
        }
        end(&removed, &context)
        return new << 12
    }

    // MARK: What a word is

    /// What a word that processes wait on is to them: for a mapping that is inherited as
    /// shared, the object and the byte of it, which are the same wherever it is mapped; else
    /// nil, and the word is the address in this space. It must be writable, as stock's
    /// `umtx_key_get` asks. `object` gets a use of the object: while the caller has it, no
    /// other object can have the same address. `EFAULT`.
    public borrowing func sharedPlace(
        of address: UInt64, _ object: inout World.ObjectUse?, _ context: inout Sleepable
    ) throws(Errno) -> (object: ObjectRef, offset: UInt64)? {
        // A write fault, so that shared memory has its object before it is named.
        do throws(FaultRefusal) {
            _ = try fault(address >> 12, .write, holding: false, grows: true, &context)
        } catch {
            throw .EFAULT
        }
        return withShared(&context) { map, _ -> (ObjectRef, UInt64)? in
            map.areas.withEntry(at: address >> 12) { pages, area -> (ObjectRef, UInt64)? in
                if area.inheritance != .share || !area.hasObject { return nil }
                object = area.shareUse()
                return (area.object, (area.offset + ((address >> 12) - pages.first)) << 12 | (address & 4095))
            } ?? nil
        }
    }

    // MARK: Writing from outside

    /// Writes into the space, whether or not a CPU has it: `execve` puts a new program's
    /// stack there before any has. `EFAULT`, and then a part may have been written.
    public borrowing func write(_ bytes: RawSpan, at address: UInt64, _ context: inout Sleepable) throws(Errno) {
        var done = 0
        while done < bytes.byteCount {
            let at = address &+ UInt64(done)
            let offset = Int(at & 4095)
            let count = min(4096 - offset, bytes.byteCount - done)
            let frame: UInt32
            do throws(FaultRefusal) {
                frame = try fault(at >> 12, .write, holding: true, grows: true, &context)
            } catch {
                throw .EFAULT
            }
            world.write(bytes.extracting(done..<done + count), toFrame: frame, at: offset)
            world.releaseHeld(frame, written: true, &context)
            done += count
        }
    }

    // MARK: For tests

    /// How many objects the entry at `address` shows, one behind the other: the collapse
    /// keeps it small. 0 without an entry or an object. Nothing else may fault here meanwhile.
    public borrowing func chainLength(at address: UInt64, _ context: inout Sleepable) -> Int {
        withShared(&context) { map, context in
            var next = map.areas.withEntry(at: address >> 12) { _, area in area.hasObject ? area.object : .none } ?? .none
            var count = 0
            while next != .none {
                count += 1
                next = world[next].withLock(&context) { state, _ in state.backingObject }
            }
            return count
        }
    }

    // MARK: The end

    /// Takes every mapping away and ends every entry. No thread has the space and no CPU uses
    /// it. Once; afterwards it has no tables.
    public borrowing func endAll(_ context: inout Sleepable) {
        withExclusive(&context) { map, context in world.end(tables, &context) }
        var cursor: UInt64 = 0
        while true {
            var use: World.ObjectUse? = nil
            let next: UInt64? = withExclusive(&context) { map, _ in
                map.areas.updateEntry(atOrAfter: cursor) { pages, area in
                    use = area.takeUse()
                    return pages.end
                }
            }
            if let use = use.take() { world.end(use, &context) }
            guard let next else { return }
            cursor = next
        }
    }
}
