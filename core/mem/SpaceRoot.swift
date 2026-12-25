// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// The page tables of one address space, and what is done with them (docs/lld/address-spaces.md,
// The page tables, Removing a range, A fault). It races, so it is written against a world.
//
// Between clearing an entry and freeing its frame there is always a shoot-down. Whoever takes
// an entry out while a CPU may remember it holds its frame until that is over, and counts
// itself in the space's `pending`:
//
// - A *hold* keeps the frame, and tells `removeMappings` that some CPU may still have it.
// - `pending` tells `enter` that an entry it finds empty may still be remembered. It then
//   shoots the page down itself, before it enters another frame there.

/// The address of a space's root, as a record of a mapping names it.
public struct SpaceRef: Equatable, Sendable {
    public let rawValue: UInt64
    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }
}

/// What `enter` found and did.
public enum Entered: Equatable, Sendable {
    case entered
    /// The entry was right: that frame, with at least those rights.
    case already
    /// Another frame is there, and the caller did not ask to replace it.
    case occupied(UInt32)
    /// The frame's record is in its list and the entry is not valid yet: `settle`, with this
    /// number, makes it valid.
    case notValid(UInt64)
}

/// What address spaces need of their world.
public protocol SpaceWorld: MemoryWorld {
    associatedtype Tables: EntryTables & ~Copyable

    subscript(space space: SpaceRef) -> SpaceCore<Self> { borrow }
    /// Another reference to a space that a record names, under the lock of the record's list.
    func refer(to space: SpaceRef)
    /// Ends a reference that `refer` made. Where no spin lock is held.
    func release(_ space: SpaceRef)

    // The records of mappings: four words each. 0 is no record.

    /// Never waits, and may be called under a space's `tables`. 0 without memory.
    func takeRecord() -> UInt64
    func giveRecord(_ record: UInt64)
    func load(record: UInt64, _ word: Int) -> UInt64
    func store(record: UInt64, _ word: Int, _ value: UInt64)

    // What a frame's record says. The lock of its list of mappings guards it all.

    func withMappingList<C: Context & ~Copyable, R>(_ frame: UInt32, _ context: inout C, _ body: (inout Spinning) -> R) -> R
    func mappings(_ frame: UInt32) -> (first: UInt64, last: UInt64)
    func setMappings(_ frame: UInt32, first: UInt64, last: UInt64)
    func holds(_ frame: UInt32) -> UInt32
    func addHold(_ frame: UInt32)
    /// True: it was the last, and no object has the frame. The caller frees it.
    func dropHold(_ frame: UInt32) -> Bool
    func freeHeldFrame(_ frame: UInt32)
    /// Before the frame is mapped with these rights: the instruction cache is made to agree
    /// with memory before the first executable mapping, and again after a writable one.
    func prepareMapping(_ frame: UInt32, _ protection: Protection)

    // This CPU, and the CPUs of a space.

    func loadUserRoot(_ root: Address<Physical>)
    func loadKernelRoot()
    /// This CPU forgets a program's page: `invalidateHere(page:)`.
    func invalidateHere(userPage page: UInt64)
    /// `ShootDown.shootDown` for `pages` pages of this space, from page `first`.
    func shootDown(_ first: UInt64, pages: UInt64, of space: SpaceRef, _ context: inout Sleepable)
    /// Every CPU forgets everything.
    func shootDownAll(_ context: inout Sleepable)

    /// The kernel's step, `true`, which a model replaces to see that it is needed: the old
    /// page is shot down before another is entered in its place.
    func shootsDownBeforeReplacing() -> Bool
}

extension SpaceWorld {
    @inline(__always) public func shootsDownBeforeReplacing() -> Bool { true }
}

/// What the `tables` lock of a space guards.
public struct ProgramTables<W: SpaceWorld>: ~Copyable {
    let table: W.Tables
    /// The space has ended: there are no tables any more.
    let ended: W.Plain
    /// Entries that were taken out, and whose shoot-down is not over.
    let pending: W.Plain
    /// How many were ever taken out that way.
    let removals: W.Plain

    init(_ world: W, _ table: consuming W.Tables) {
        self.table = table
        ended = world.makePlain("space ended", 0)
        pending = world.makePlain("space pending", 0)
        removals = world.makePlain("space removals", 0)
    }

    var isEnded: Bool { ended.load() != 0 }
}

/// One space's root and tables. In the kernel a `SpaceRoot` is one, and outlives the space
/// while somebody removes mappings.
public struct SpaceCore<W: SpaceWorld>: ~Copyable, @unchecked Sendable {
    /// All that `core/exec` knows of a space.
    public let user: UserRoot<W>
    private let world: W
    private let lock: W.Lock
    private let state: Cell<ProgramTables<W>>

    public init(_ world: W, _ table: consuming W.Tables) {
        self.world = world
        user = UserRoot(table.root, world)
        lock = world.makeLock("space tables", .spaceTables)
        state = Cell(ProgramTables(world, table))
    }

    public borrowing func withLock<C: Context & ~Copyable, R>(
        _ context: inout C, _ body: (inout ProgramTables<W>, inout Spinning) -> R
    ) -> R {
        world.withLock(lock, &context) { spinning in
            // Sound: the lock is held, so this is the only access.
            unsafe state.withValue { body(&$0, &spinning) }
        }
    }
}

/// How far `enter` came under the lock.
private enum EnterStep {
    case done(Entered)
    case failed(Errno)
    /// The entry had this frame, which is taken out. The number of `removals` with it.
    case replaced(UInt32, UInt64)
    /// The entry is empty, and a CPU may still remember what it had.
    case flush(UInt64)
}

/// The pages that one hold of `tables` goes through: those of one table of level 0.
private var piecePages: UInt64 { 512 }

extension SpaceWorld {
    // MARK: One page

    /// Enters `frame` at `page`, for a fault: its caller holds the map, at least shared, and
    /// has a read or a claim on the frame's slot, so the frame stays.
    ///
    /// Rights are only added. Where another frame is mapped, `replacing` says whether it is
    /// taken out, shot down, and only then replaced; otherwise the caller is told. `ENOMEM`,
    /// and nothing is changed: all memory is taken before anything is cleared. Either way
    /// this CPU forgets what it had of the page.
    ///
    /// Not `valid`: for a page from an object behind (A fault, step 7). The record goes into
    /// the frame's list and the entry stays empty of rights, until `settle`. Whoever takes the
    /// mappings of the frame away from then on finds the record. An entry that maps the frame
    /// already gets the rights at once, since whoever takes it away finds it there.
    public func enter(
        _ space: SpaceRef, page: UInt64, frame: UInt32, _ protection: Protection, _ type: MemoryType,
        replacing: Bool, valid: Bool = true, _ context: inout Sleepable
    ) throws(Errno) -> Entered {
        precondition(protection != .none, "a page is entered with no rights")
        var record: UInt64 = 0
        defer { if record != 0 { giveRecord(record) } }
        /// The `removals` that a shoot-down of this call has come after.
        var covered = UInt64.max
        while true {
            let step: EnterStep = self[space: space].withLock(&context) { tables, spinning in
                precondition(!tables.isEnded, "a page is entered into a space that has ended")
                do throws(Errno) {
                    try tables.table.makePlace(page)
                    if case .kept(let other) = tables.table.entry(page) {
                        // A range is cleared with the map held exclusively, so this is another
                        // fault's entry that is not valid yet. No CPU has it.
                        let isPending = withMappingList(other, &spinning) { _ in isLinked(other, space, page) }
                        if !isPending { panic("page \(hex: page) is entered while its range is cleared") }
                        // One that is for this frame is shared with its maker.
                        if other == frame && !valid { return .done(.notValid(tables.removals.load())) }
                        dropPending(tables, space, page, other, &spinning)
                    }
                    switch tables.table.entry(page) {
                    case .kept: panic("page \(hex: page) is still not empty")
                    case .page(let found, let had, let type) where found == frame:
                        if had.contains(protection) { return .done(.already) }
                        let both = had.union(protection)
                        withMappingList(frame, &spinning) { _ in prepareMapping(frame, both) }
                        try tables.table.map(page, frame, both, type)
                        return .done(.entered)
                    case .page(let other, _, _):
                        if !replacing { return .done(.occupied(other)) }
                        if record == 0 { record = takeRecord() }
                        if record == 0 { return .failed(.ENOMEM) }
                        takeOut(tables, space, page, other, &spinning)
                        if shootsDownBeforeReplacing() { return .replaced(other, tables.removals.load()) }
                        // Planted: the new entry is made before the old one is shot down.
                        var failure: Errno? = nil
                        withMappingList(frame, &spinning) { _ in
                            do throws(Errno) {
                                try tables.table.map(page, frame, protection, type)
                                link(record, frame, space, page)
                            } catch {
                                failure = error
                            }
                        }
                        if let failure { throw failure }
                        record = 0
                        return .replaced(other, tables.removals.load())
                    case .none:
                        let removals = tables.removals.load()
                        if tables.pending.load() != 0 && covered != removals { return .flush(removals) }
                        if record == 0 { record = takeRecord() }
                        if record == 0 { return .failed(.ENOMEM) }
                        var failure: Errno? = nil
                        withMappingList(frame, &spinning) { _ in
                            if !valid {
                                tables.table.keep(page, frame)
                                link(record, frame, space, page)
                                return
                            }
                            prepareMapping(frame, protection)
                            do throws(Errno) {
                                try tables.table.map(page, frame, protection, type)
                                link(record, frame, space, page)
                            } catch {
                                failure = error
                            }
                        }
                        if let failure { throw failure }
                        record = 0
                        return .done(valid ? .entered : .notValid(removals))
                    }
                } catch {
                    return .failed(error)
                }
            }
            switch step {
            case .done(let result):
                if case .occupied = result { return result }
                invalidateHere(userPage: page)
                return result
            case .failed(let error):
                throw error
            case .replaced(let other, let removals):
                shootDown(page, pages: 1, of: space, &context)
                finishRemoval(space, other, &context)
                covered = removals
                if !shootsDownBeforeReplacing() { return .entered }
            case .flush(let removals):
                shootDown(page, pages: 1, of: space, &context)
                covered = removals
            }
        }
    }

    /// The second half of an entry that was made not valid: with `isNewest`, the rights are
    /// given; without, the entry and its record go. `number` is what `enter` said. An entry
    /// that somebody has taken away meanwhile stays away, and the access faults again.
    public func settle(
        _ space: SpaceRef, page: UInt64, frame: UInt32, _ protection: Protection, _ type: MemoryType,
        number: UInt64, isNewest: Bool, _ context: inout Sleepable
    ) throws(Errno) {
        let failure: Errno? = self[space: space].withLock(&context) { tables, spinning in
            precondition(!tables.isEnded, "a page is entered into a space that has ended")
            guard case .kept(let found) = tables.table.entry(page), found == frame,
                  withMappingList(frame, &spinning, { _ in isLinked(frame, space, page) }) else { return nil }
            // Somebody has taken a mapping out of this space since. It may have been this
            // entry, which another fault has then made anew without having looked for us.
            if !isNewest || tables.removals.load() != number {
                dropPending(tables, space, page, frame, &spinning)
                return nil
            }
            var failure: Errno? = nil
            withMappingList(frame, &spinning) { _ in
                prepareMapping(frame, protection)
                do throws(Errno) {
                    try tables.table.map(page, frame, protection, type)
                } catch {
                    failure = error
                }
            }
            if failure != nil { dropPending(tables, space, page, frame, &spinning) }
            return failure
        }
        invalidateHere(userPage: page)
        if let failure { throw failure }
    }

    /// Takes out an entry that was never valid, with its record. No CPU has it, so there is
    /// nothing to shoot down, and no hold is needed. Under `tables`.
    func dropPending(
        _ tables: borrowing ProgramTables<Self>, _ space: SpaceRef, _ page: UInt64, _ frame: UInt32,
        _ context: inout Spinning
    ) {
        withMappingList(frame, &context) { _ in
            unlink(frame, space, page)
            tables.table.clear(page)
        }
        tables.removals.store(tables.removals.load() + 1)
    }

    /// Takes away a mapping of `page` that is not of `frame`, and shoots the page down: what
    /// is done when `frame` has become the page and cannot be entered, or is not to be. The
    /// map is held, at least shared.
    public func removeOthers(_ space: SpaceRef, page: UInt64, than frame: UInt32, _ context: inout Sleepable) {
        var taken: UInt32? = nil
        var isStale = false
        self[space: space].withLock(&context) { tables, spinning in
            precondition(!tables.isEnded, "a page is removed from a space that has ended")
            switch tables.table.entry(page) {
            case .page(let found, _, _) where found != frame:
                takeOut(tables, space, page, found, &spinning)
                taken = found
            case .kept(let found) where found != frame:
                if withMappingList(found, &spinning, { _ in isLinked(found, space, page) }) {
                    dropPending(tables, space, page, found, &spinning)
                }
            default: break
            }
            isStale = tables.pending.load() != 0
        }
        if isStale { shootDown(page, pages: 1, of: space, &context) }
        if let taken { finishRemoval(space, taken, &context) }
    }

    /// Takes the entry of `page` out if it names `frame`, and shoots the page down: what a
    /// fault does that finds, after it has entered a page from below, that it is not the
    /// newest. The map is held, at least shared. The shoot-down is made in any case, since
    /// another may have taken the entry out and not yet be done.
    public func remove(_ space: SpaceRef, page: UInt64, frame: UInt32, _ context: inout Sleepable) {
        let isMine = self[space: space].withLock(&context) { tables, spinning in
            precondition(!tables.isEnded, "a page is removed from a space that has ended")
            guard case .page(let found, _, _) = tables.table.entry(page), found == frame else { return false }
            takeOut(tables, space, page, frame, &spinning)
            return true
        }
        shootDown(page, pages: 1, of: space, &context)
        if isMine { finishRemoval(space, frame, &context) }
    }

    /// Holds the frame, takes its record out and empties the entry. Under `tables`, and all
    /// under the list's lock: who finds the hold there must come after the entry's change,
    /// so that its shoot-down leaves no CPU with the old one.
    func takeOut(
        _ tables: borrowing ProgramTables<Self>, _ space: SpaceRef, _ page: UInt64, _ frame: UInt32,
        _ context: inout Spinning
    ) {
        withMappingList(frame, &context) { _ in
            addHold(frame)
            unlink(frame, space, page)
            tables.table.clear(page)
        }
        tables.pending.store(tables.pending.load() + 1)
        tables.removals.store(tables.removals.load() + 1)
    }

    /// After the shoot-down of what `takeOut` took.
    func finishRemoval<C: Context & ~Copyable>(_ space: SpaceRef, _ frame: UInt32, _ context: inout C) {
        let isFree = self[space: space].withLock(&context) { tables, spinning in
            tables.pending.store(tables.pending.load() - 1)
            return withMappingList(frame, &spinning) { _ in dropHold(frame) }
        }
        if isFree { freeHeldFrame(frame) }
    }

    // MARK: Ranges

    /// Calls `body` for each entry of the range that is not empty, with `tables` held for the
    /// entries of one table at a time.
    private func forEachEntry<C: Context & ~Copyable>(
        _ space: SpaceRef, _ first: UInt64, _ end: UInt64, _ context: inout C,
        _ body: (borrowing ProgramTables<Self>, UInt64, inout Spinning) -> Void
    ) {
        var cursor = first
        while cursor < end {
            self[space: space].withLock(&context) { tables, spinning in
                precondition(!tables.isEnded, "the tables of a space that has ended")
                cursor = tables.table.firstPlace(cursor, before: end)
                if cursor == end { return }
                let piece = min(end, (cursor | (piecePages - 1)) + 1)
                while let page = tables.table.next(cursor, before: piece) {
                    body(tables, page, &spinning)
                    cursor = page + 1
                }
                cursor = piece
            }
        }
    }

    /// Takes every mapping of the range away, and shoots the range down (Removing a range,
    /// steps 2 and 3). The caller holds the map exclusively: no fault runs in the range.
    /// Frames that have left their object meanwhile are freed. It needs no memory.
    public func clear(_ space: SpaceRef, _ span: PageSpan, _ context: inout Sleepable) {
        forEachEntry(space, span.first, span.end, &context) { tables, page, spinning in
            switch tables.table.entry(page) {
            case .page(let frame, _, _):
                withMappingList(frame, &spinning) { _ in
                    addHold(frame)
                    unlink(frame, space, page)
                    // Under the list's lock, as in `takeOut`.
                    tables.table.keep(page, frame)
                }
            case .kept: panic("two clear page \(hex: page) at once")
            case .none: break
            }
        }
        // Also where nothing was found: `removeMappings` may have emptied entries, and not be
        // done with its shoot-down. No translation may be left when the range is free again.
        shootDown(span.first, pages: span.count, of: space, &context)
        forEachEntry(space, span.first, span.end, &context) { tables, page, spinning in
            guard case .kept(let frame) = tables.table.entry(page) else { return }
            let isFree = withMappingList(frame, &spinning) { _ in dropHold(frame) }
            tables.table.clear(page)
            // Frames come after `tables` in the order of locks.
            if isFree { freeHeldFrame(frame) }
        }
    }

    /// Takes from the range every right that `protection` does not give, and shoots it down.
    /// What it adds, the next fault does. With no rights at all this is `clear`. The caller
    /// holds the map exclusively. A caller that is not `shooting` shoots the range down
    /// itself before it gives the map back.
    public func restrict(
        _ space: SpaceRef, _ span: PageSpan, to protection: Protection, shooting: Bool = true,
        _ context: inout Sleepable
    ) {
        if protection == .none { return clear(space, span, &context) }
        // As on stock, what may be written or run can be read.
        let allowed = protection.union(.read)
        forEachEntry(space, span.first, span.end, &context) { tables, page, _ in
            guard case .page(let frame, let had, let type) = tables.table.entry(page) else { return }
            let left = had.intersection(allowed)
            if left == had { return }
            do throws(Errno) {
                try tables.table.map(page, frame, left, type)
            } catch {
                panic("an entry cannot be restricted: error \(error.rawValue)")
            }
        }
        // As in `clear`.
        if shooting { shootDown(span.first, pages: span.count, of: space, &context) }
    }

    // MARK: The end

    /// Takes every mapping out of its frame's list, and frees the tables. No thread has the
    /// space and no CPU uses it, so there is nothing to shoot down. Once; a space must be
    /// ended before its last reference goes, since its records name it without one.
    public func end<C: Context & ~Copyable>(_ space: SpaceRef, _ context: inout C) {
        let limit = self[space: space].withLock(&context) { tables, _ in tables.table.pageLimit }
        forEachEntry(space, 0, limit, &context) { tables, page, spinning in
            guard case .page(let frame, _, _) = tables.table.entry(page) else {
                panic("page \(hex: page) of a space that ends is still being cleared")
            }
            withMappingList(frame, &spinning) { _ in unlink(frame, space, page) }
            tables.table.clear(page)
        }
        precondition(self[space: space].user.isUnused, "a space ends that a CPU uses")
        self[space: space].withLock(&context) { tables, _ in
            precondition(!tables.isEnded, "a space ends twice")
            tables.ended.store(1)
        }
        freeTables(self[space: space], &context)
    }

    /// Of a space that has ended, so nobody else looks at them. In pieces, since the lock has
    /// interrupts masked.
    private func freeTables<C: Context & ~Copyable>(_ space: borrowing SpaceCore<Self>, _ context: inout C) {
        while !space.withLock(&context, { tables, _ in tables.table.freeSome() }) {}
    }

    /// For a `deinit`: a space that was never ended may go if it has no page.
    public func endUnused<C: Context & ~Copyable>(_ space: borrowing SpaceCore<Self>, _ context: inout C) {
        let isMine = space.withLock(&context) { tables, _ in
            if tables.isEnded { return false }
            if tables.table.next(0, before: tables.table.pageLimit) != nil {
                panic("a space with pages is dropped without its end")
            }
            tables.ended.store(1)
            return true
        }
        if isMine { freeTables(space, &context) }
    }

    // MARK: Looking

    /// What the entry of `page` says now. It may change at once.
    public func entry<C: Context & ~Copyable>(_ space: SpaceRef, page: UInt64, _ context: inout C) -> SpaceEntry {
        self[space: space].withLock(&context) { tables, _ in
            tables.isEnded ? .none : tables.table.entry(page)
        }
    }
}
