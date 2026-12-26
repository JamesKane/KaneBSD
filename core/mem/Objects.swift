// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The steps that are done with memory objects (docs/lld/address-spaces.md, A fault, Taking
// pages out, For the kernel itself, Uses). They race, so they are written against a world.

extension ObjectCore {
    /// Every page goes. Nobody has a use of the object, so nobody reads one or has a claim.
    borrowing func freePages<C: Context & ~Copyable>(_ world: W, _ context: inout C) {
        var cursor: UInt64 = 0, kept: UInt64 = 0
        while true {
            var frame: UInt32 = 0
            let found: UInt64? = withLock(&context) { state, spinning in
                guard let page = state.nextPage(from: cursor, before: .max) else {
                    state.trim(kept..<PageNode.pageLimit)
                    return nil
                }
                state.trim(from: &kept, to: page)
                frame = state.change(page, &spinning) { slot in
                    _ = slot.leave()
                    return slot.remove()
                }
                return page
            }
            guard let page = found else { return }
            if world.leave(frame) { world.freeFrame(frame) }
            cursor = page + 1
        }
    }
}

/// What `withPage` found under the lock.
private enum PageFound { case page, hole, busy, claimed }

extension ObjectWorld {
    /// A world without vnodes has no owners.
    public func releaseOwner(_ owner: UInt64, _ context: inout Sleepable) {}

    // MARK: The end

    /// What `giveBackLast` does (Uses): the count goes to 0 under the object's lock, unless
    /// somebody has a use again. An anonymous object's pages are freed. A file's stay, since
    /// they are the file's, until its last reference goes.
    ///
    /// The use of the backing is given back here, and if that was the last, the loop goes
    /// on with the backing. So a long chain needs no stack.
    public func end(lastUseOf object: ObjectRef, _ context: inout Sleepable) {
        var object = object
        while true {
            var backing: ObjectUse? = nil
            var isFile = false
            var owner: UInt64 = 0
            let isLast = self[object].withLock(&context) { state, spinning in
                if !giveBackLastUse(object, &spinning) { return false }
                backing = state.takeBacking()
                isFile = state.kind == .file
                if isFile {
                    owner = state.owner
                    if owner != 0 { state.setOwner(0) }
                }
                return true
            }
            if !isLast { return }
            if owner != 0 { releaseOwner(owner, &context) }
            if !isFile { self[object].freePages(self, &context) }
            forget(object)
            guard let use = backing.take(), let next = endUnlessLast(use) else { return }
            object = next
        }
    }

    // MARK: Shadows

    /// A new anonymous object in front of the one of `backing`, whose page `offset` is its
    /// page 0. The use becomes the new one's. `ENOMEM`, and then the use is dropped.
    public func makeShadow<C: Context & ~Copyable>(
        of backing: consuming ObjectUse, offset: UInt64, pages: UInt64, _ context: inout C
    ) throws(Errno) -> ObjectUse {
        precondition(offset <= PageNode.pageLimit && pages <= PageNode.pageLimit, "a shadow beyond every object")
        let new = try makeObject(pages: pages)
        self[object(backing)].withLock(&context) { state, _ in
            // Now a chain sees it too.
            if state.kind == .anonymous { state.setSoleView(false) }
        }
        var backing: ObjectUse? = backing
        self[object(new)].withLock(&context) { state, _ in
            if let use = backing.take() { state.setBacking(use, offset: offset) }
        }
        return new
    }

    // MARK: Taking pages out

    /// The pages of the range leave the object, for `munmap` of a part, `MADV_FREE` and
    /// truncation. Whoever can put one in again is the caller's to see to: a new size, or no
    /// entry that shows the range. The caller has a use or a reference, and no claim here.
    public func takeOut(_ object: ObjectRef, _ pages: Range<UInt64>, _ context: inout Sleepable) {
        if pages.isEmpty { return }
        var cursor = pages.lowerBound, kept = cursor
        while true {
            var frame: UInt32 = 0
            var isBusy = false
            let found: UInt64? = self[object].withLock(&context) { state, spinning in
                guard let page = state.nextPage(from: cursor, before: pages.upperBound) else {
                    state.trim(kept..<pages.upperBound)
                    return nil
                }
                state.trim(from: &kept, to: page)
                // Claimed, or somebody else takes it out.
                isBusy = state.slot(page).isBusy
                if !isBusy { frame = state.change(page, &spinning) { $0.leave() } }
                return page
            }
            guard let page = found else { return }
            if isBusy {
                self[object].waitUntilFree(page, &context)
                cursor = page
                continue
            }
            self[object].waitForReaders(page, &context)
            removeMappings(frame, &context)
            self[object].withLock(&context) { state, spinning in
                _ = state.change(page, &spinning) { $0.remove() }
            }
            if leave(frame) { freeFrame(frame) }
            cursor = page + 1
        }
    }

    /// The object has `pages` pages from now on. The size is changed first, so that nobody
    /// puts a page in behind it, and the pages there are taken out after that.
    public func resize(_ object: ObjectRef, to pages: UInt64, _ context: inout Sleepable) {
        precondition(pages <= PageNode.pageLimit, "an object larger than every program")
        let old = self[object].withLock(&context) { state, _ in
            let old = state.pages
            state.setPages(pages)
            return old
        }
        if pages < old { takeOut(object, pages..<old, &context) }
    }

    // MARK: For the kernel itself

    /// Lends `body` the frame of a page, for `tmpfs` and `execve`. For a write the page is
    /// made, zeroed, if it is missing. For a read of a hole the frame is `zeros`, which all
    /// share and nobody writes. Never waits for memory: `ENOMEM`, and no claim is left.
    ///
    /// The object has no backing: what is behind a shadow is a fault's to find. `body` waits
    /// for nothing, since a page is being read.
    public func withPage<R>(
        _ object: ObjectRef, _ page: UInt64, isWrite: Bool, zeros: UInt32, _ context: inout Sleepable,
        _ body: (UInt32) -> R
    ) throws(Errno) -> R {
        var frame = zeros
        while true {
            var failure: Errno? = nil
            let found: PageFound = self[object].withLock(&context) { state, spinning in
                if page >= state.pages { panic("page \(page) of an object of \(state.pages)") }
                precondition(!state.hasBacking, "the kernel asks a shadow for a page")
                let slot = state.slot(page)
                if slot.isBusy { return .busy }
                if case .resident = slot.state {
                    frame = state.change(page, &spinning) { $0.read() }
                    return .page
                }
                if !isWrite { return .hole }
                do throws(Errno) {
                    try state.claim(page, &spinning)
                } catch {
                    failure = error
                }
                return .claimed
            }
            if let failure { throw failure }
            switch found {
            case .busy:
                self[object].waitUntilFree(page, &context)
                continue
            case .hole:
                return body(zeros)
            case .claimed:
                do throws(Errno) {
                    frame = try takeFrame()
                } catch {
                    giveUpClaim(object, page, &context)
                    throw error
                }
                zero(frame)
                let isFilled = self[object].withLock(&context) { state, spinning in
                    if !state.fill(page, frame, &spinning) { return false }
                    enter(frame, object, page: page)
                    return true
                }
                // As a page beyond the end: the caller lets nobody cut the object meanwhile.
                if !isFilled { panic("page \(page) went while the kernel made it") }
            case .page: break
            }
            let result = body(frame)
            endRead(object, page, &context)
            return result
        }
    }

    // MARK: The ends of a read and of a claim

    fileprivate func endRead<C: Context & ~Copyable>(_ object: ObjectRef, _ page: UInt64, _ context: inout C) {
        self[object].withLock(&context) { state, spinning in
            _ = state.change(page, &spinning) { $0.endRead() }
        }
    }

    fileprivate func giveUpClaim<C: Context & ~Copyable>(_ object: ObjectRef, _ page: UInt64, _ context: inout C) {
        self[object].withLock(&context) { state, spinning in
            state.change(page, &spinning) { $0.giveUp() }
        }
    }
}

// MARK: A fault's way down a chain

/// What a step of a `PageWalk` found.
public enum PageLook: Equatable, Sendable {
    /// The walk reads the page, in the first object or in one behind it.
    case resident
    /// Somebody else has the page: `giveUpToWait`.
    case busy
    /// The first object had no page, and the walk has the claim on its slot. Look on.
    case claimed
    /// The walk has gone on to the object behind. Look on.
    case down
    /// No object has the page: it is zeros, and `put` makes it in the first object.
    case zero
    /// The last object is a file's, and the walk has the claim on the page's slot there (or
    /// it is the first one): `put` makes it there.
    case file
    /// Past the end of the object or of the file, or the file has gone and the page is not
    /// in memory.
    case refused
}

private enum Holding: Equatable { case nothing, claim, read(UInt32) }

/// The steps 3 to 7 of a fault on the objects. It begins at a page of the first object, and
/// `look` is called until it says something else than `claimed` or `down`.
///
/// It has a use of every object that it has passed, the claim on the first slot, and a read
/// or a second claim where it stopped. All of it is given back when it goes, so it cannot
/// be forgotten. It goes where no spin lock is held.
public struct PageWalk<W: ObjectWorld>: ~Copyable {
    private let world: W
    private let first: W.ObjectUse
    /// The page in the first object.
    public let page: UInt64
    /// Where the walk stands, and the page there.
    private var object: ObjectRef
    private var at: UInt64
    /// How many backings it has gone down. It has a use of each of those objects.
    private var depth = 0
    private var top = Holding.nothing
    /// What it holds in an object behind the first.
    private var below = Holding.nothing
    private var isOver = false

    public init(_ world: W, _ first: consuming W.ObjectUse, page: UInt64) {
        self.world = world
        object = world.object(first)
        self.first = first
        self.page = page
        at = page
    }

    /// The frame of the page in the first object, which the walk reads.
    public var frame: UInt32? {
        if case .read(let frame) = top { frame } else { nil }
    }
    /// The frame that it reads in an object behind: the page to enter for a read, or to copy.
    public var frameBelow: UInt32? {
        if case .read(let frame) = below { frame } else { nil }
    }

    /// The next step. `ENOMEM` when a claim cannot be noted.
    public mutating func look(_ context: inout Sleepable) throws(Errno) -> PageLook {
        precondition(!isOver, "a walk that has ended goes on")
        let result = top == .nothing ? try lookFirst(&context) : try lookOn(&context)
        if result != .claimed && result != .down { isOver = true }
        return result
    }

    private mutating func lookFirst(_ context: inout Sleepable) throws(Errno) -> PageLook {
        let page = at
        var held = Holding.nothing
        var failure: Errno? = nil
        let result: PageLook = world[object].withLock(&context) { state, spinning in
            if page >= state.pages { return .refused }
            let slot = state.slot(page)
            if slot.isBusy { return .busy }
            if case .resident = slot.state {
                held = .read(state.change(page, &spinning) { $0.read() })
                return .resident
            }
            if state.isDead { return .refused }
            do throws(Errno) {
                try state.claim(page, &spinning)
                held = .claim
            } catch {
                failure = error
            }
            return .claimed
        }
        if let failure { throw failure }
        top = held
        return result
    }

    private mutating func lookOn(_ context: inout Sleepable) throws(Errno) -> PageLook {
        // Before the look, which a collapse would make stale.
        world.collapse(object, &context)
        let here = object, page = at, isFirst = depth == 0
        var held = Holding.nothing
        var failure: Errno? = nil
        var next = ObjectRef.none
        var offset: UInt64 = 0
        // One hold of the lock for the look and the use of the backing: between two, a
        // collapse could move the page into this object, and the walk would miss it.
        let result: PageLook = world[here].withLock(&context) { state, spinning in
            if !isFirst {
                if page >= state.pages { return state.kind == .file ? .refused : .zero }
                let slot = state.slot(page)
                if slot.isBusy { return .busy }
                if case .resident = slot.state {
                    held = .read(state.change(page, &spinning) { $0.read() })
                    return .resident
                }
                if state.isDead { return .refused }
            }
            if state.hasBacking {
                offset = state.offset
                let kept = state.withBacking { use in world.keep(world.share(use)) }
                next = ObjectRef(kept!)
                return .down
            }
            if state.kind != .file { return .zero }
            if !isFirst {
                do throws(Errno) {
                    try state.claim(page, &spinning)
                    held = .claim
                } catch {
                    failure = error
                }
            }
            return .file
        }
        if let failure { throw failure }
        below = held
        if result == .down {
            // Planted: the use of an object is given back on the way down.
            if depth > 0 && !world.holdsPassedObjects() { _ = world.takeBack(here.rawValue) }
            object = next
            // Both are below the limit of pages, so the sum does not overflow.
            at = page + offset
            depth += 1
        }
        return result
    }

    /// A frame with the page's contents ends a claim: that of the object behind, if there is
    /// one, and else that of the first object. From then on the walk reads it there. False,
    /// and the frame is still the caller's, when the object has no such page any more.
    public mutating func put(_ frame: UInt32, _ context: inout Sleepable) -> Bool {
        let isBelow = below == .claim
        precondition(isBelow || top == .claim, "a page is put where there is no claim")
        let place = isBelow ? object : world.object(first), number = isBelow ? at : page
        let isFilled = world[place].withLock(&context) { state, spinning in
            if !state.fill(number, frame, &spinning) { return false }
            world.enter(frame, place, page: number)
            return true
        }
        if !isFilled { return false }
        if isBelow { below = .read(frame) } else { top = .read(frame) }
        return true
    }

    /// The claim on the first object's slot goes before the walk does. Only a planted step of
    /// a model does this: a page from below is entered with the claim held.
    public mutating func giveUpFirstClaim(_ context: inout Sleepable) {
        precondition(top == .claim, "no claim to give up")
        world.giveUpClaim(world.object(first), page, &context)
        top = .nothing
    }

    /// The second look, for who has entered a page from below: false when a slot above it is
    /// no longer empty. The first one is the walk's own.
    public borrowing func isStillEmptyAbove(_ context: inout Sleepable) -> Bool {
        var current = world.object(first), number = page
        var level = 0
        while level < depth {
            var next = ObjectRef.none
            var offset: UInt64 = 0
            let isEmpty = world[current].withLock(&context) { state, _ in
                if level > 0 && state.slot(number) != .empty { return false }
                next = state.backingObject
                offset = state.offset
                return true
            }
            if !isEmpty { return false }
            current = next
            number += offset
            level += 1
        }
        return true
    }

    /// Whether others may see the first object's pages (Replacing a page).
    public borrowing func isSoleView(_ context: inout Sleepable) -> Bool {
        world[world.object(first)].withLock(&context) { state, _ in state.isSoleView }
    }

    /// After `busy`: gives everything back, and leaves what to wait for. The caller gives
    /// its map back before it waits.
    public consuming func giveUpToWait() -> PageWait<W> {
        let use: W.ObjectUse
        if depth == 0 {
            use = world.share(first)
        } else {
            let kept = world.takeBack(object.rawValue)
            use = world.share(kept)
            _ = world.keep(kept)
        }
        return PageWait(world, use, at)
    }

    deinit {
        world.masked { masked in
            if below != .nothing { end(below, object, at, &masked) }
            if top != .nothing { end(top, world.object(first), page, &masked) }
        }
        // The uses of the passed objects, from the front. While this walk has its use of an
        // object's backing, no collapse takes that out of the object, so the link is read
        // before the object's own use goes.
        var current = world.object(first)
        var level = 0
        while level < depth {
            var next = ObjectRef.none
            world.masked { masked in
                next = world[current].withLock(&masked) { state, _ in state.backingObject }
            }
            // Dropped, with no lock held.
            if level > 0 && world.holdsPassedObjects() { _ = world.takeBack(current.rawValue) }
            current = next
            level += 1
        }
        if depth > 0 { _ = world.takeBack(current.rawValue) }
    }

    private func end(_ holding: Holding, _ object: ObjectRef, _ page: UInt64, _ context: inout Masked) {
        switch holding {
        case .nothing: break
        case .claim: world.giveUpClaim(object, page, &context)
        case .read: world.endRead(object, page, &context)
        }
    }
}

/// A page that somebody else had, with a use of its object so that it can be waited for.
public struct PageWait<W: ObjectWorld>: ~Copyable {
    private let world: W
    private let use: W.ObjectUse
    private let page: UInt64

    init(_ world: W, _ use: consuming W.ObjectUse, _ page: UInt64) {
        self.world = world
        self.use = use
        self.page = page
    }

    /// Sleeps until nobody has the page. The caller holds nothing, and begins the fault again.
    public consuming func wait(_ context: inout Sleepable) {
        world[world.object(use)].waitUntilFree(page, &context)
    }
}
