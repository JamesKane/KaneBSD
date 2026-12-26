// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What is behind a program's memory: a set of pages, some of them in an object behind it
// (docs/lld/address-spaces.md, The parts). It races, so it is written against a world. All
// that an object knows is in words of that world, by which the checker tells states apart.

/// An object that the caller knows to be there: it has a use of it, or holds the lock of an
/// object that has. In the kernel an address, in the checker a number.
public struct ObjectRef: Equatable, BitwiseCopyable, Sendable {
    public let rawValue: UInt64
    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    public static var none: ObjectRef { ObjectRef(0) }
}

public enum ObjectKind: UInt64, Sendable {
    /// Its missing pages are in its backing, or are zeros.
    case anonymous
    /// A file's: other programs and the file's own calls see the same pages.
    case file
    /// Memory of a device, or of the kernel, that is shown to a program.
    case physical
}

/// Where an object keeps the slots of its pages. The object's lock guards it.
public protocol PageSlots: ~Copyable {
    /// Empty for a page that has no place.
    borrowing func slot(_ page: UInt64) -> PageSlot
    /// `page` has a place.
    borrowing func set(_ page: UInt64, _ slot: PageSlot)
    /// Room for the slot of `page`, which stays until `trim`. `ENOMEM`, and nothing changed.
    borrowing func makePlace(_ page: UInt64) throws(Errno)
    /// The first page from `page` on, and before `end`, whose slot is not empty.
    borrowing func next(_ page: UInt64, before end: UInt64) -> UInt64?
    /// Gives back the places of these pages where a whole node is empty. It looks at the
    /// nodes of the range only.
    borrowing func trim(_ pages: Range<UInt64>)
    /// How many neighbours share a place, from a multiple of it: a power of 2.
    static var together: UInt64 { get }
}

/// What memory objects need of their world.
public protocol ObjectWorld: ExecWorld {
    associatedtype Slots: PageSlots & ~Copyable
    /// One use of an object. To drop one is allowed where no lock of a rank from `enders` on
    /// is held, and then the object is ended later if it was the last, by the ender.
    associatedtype ObjectUse: ~Copyable

    subscript(object: ObjectRef) -> ObjectCore<Self> { borrow }
    func makeSlots() -> Slots

    func object(_ use: borrowing ObjectUse) -> ObjectRef
    func share(_ use: borrowing ObjectUse) -> ObjectUse
    /// A use as a word in an object, and back: the word is the object's `rawValue`. It is
    /// taken back as often as it was kept.
    func keep(_ use: consuming ObjectUse) -> UInt64
    func takeBack(_ word: UInt64) -> ObjectUse
    /// Gives the use back if its object has another. Otherwise the object, whose use it
    /// still is: the caller ends it.
    func endUnlessLast(_ use: consuming ObjectUse) -> ObjectRef?
    /// For the end of an object, under its lock: the last use goes. False when somebody has
    /// added one since.
    func giveBackLastUse(_ object: ObjectRef, _: inout Spinning) -> Bool
    /// The last use has ended: the reference that the uses had is dropped.
    func forget(_ object: ObjectRef)
    /// Whether the object has one use only. The object's lock is held, and that of the object
    /// in front of it, from which others get to it.
    func hasOneUse(_ object: ObjectRef, _: inout Spinning) -> Bool
    /// A file's object has no use left: what its owner word says of its vnode is ended. No
    /// lock is held.
    func releaseOwner(_ owner: UInt64, _ context: inout Sleepable)
    /// A new anonymous object with its first use. `ENOMEM`.
    func makeObject(pages: UInt64) throws(Errno) -> ObjectUse

    /// A frame that no object has. None of these waits.
    func takeFrame() throws(Errno) -> UInt32
    func freeFrame(_ frame: UInt32)
    func zero(_ frame: UInt32)
    func copy(_ from: UInt32, to: UInt32)
    /// The frame's record says from now on whose it is. The object's lock is held.
    func enter(_ frame: UInt32, _ object: ObjectRef, page: UInt64)
    /// The same for collapse, with both objects' locks held.
    func move(_ frame: UInt32, to object: ObjectRef, page: UInt64)
    /// The object lets go of it. True: free it. False: it is held, and the last hold does that.
    func leave(_ frame: UInt32) -> Bool
    /// No page table names the frame when this returns, and no CPU remembers one that did.
    /// The caller reads the frame's slot, or has marked it as leaving. It may hold a program's
    /// map, and no spin lock.
    func removeMappings(_ frame: UInt32, _ context: inout Sleepable)

    /// The kernel's step, `true`, which a model replaces to see that it is needed: a walk
    /// keeps its use of every object that it has passed.
    func holdsPassedObjects() -> Bool
    /// Sleeps until `isDone` says so of the object's state, under its lock. It is asked again
    /// after whoever changes a busy slot has woken the sleepers. A model without a scheduler
    /// waits its own way.
    func sleep(on object: borrowing ObjectCore<Self>, _ context: inout Sleepable,
               until isDone: (borrowing ObjectState<Self>) -> Bool)
}

extension ObjectWorld {
    @inline(__always) public func holdsPassedObjects() -> Bool { true }

    @inline(__always) public func sleep(
        on object: borrowing ObjectCore<Self>, _ context: inout Sleepable,
        until isDone: (borrowing ObjectState<Self>) -> Bool
    ) {
        sleepOnWaiters(of: object, &context, until: isDone)
    }

    public func sleepOnWaiters(
        of object: borrowing ObjectCore<Self>, _ context: inout Sleepable,
        until isDone: (borrowing ObjectState<Self>) -> Bool
    ) {
        do throws(Errno) {
            try Exec(self).wait(object, &context, reason: waitReason("page"), deadline: nil) { state, _ -> Void? in
                isDone(state) ? () : nil
            }
        } catch {
            panic("a wait without a deadline has failed")
        }
    }
}

/// The words of one object.
public struct ObjectCore<W: ObjectWorld>: ~Copyable, @unchecked Sendable {
    private let world: W
    private let lock: W.Lock
    private let state: Cell<ObjectState<W>>

    public init(_ world: W, _ kind: ObjectKind, pages: UInt64) {
        self.world = world
        lock = world.makeLock("memory object", .memoryObject)
        state = Cell(ObjectState(world, kind, pages: pages))
    }

    /// The only way to the state. An object's lock is taken with no other of its kind held,
    /// but in collapse: first the front's, then its backing's.
    public borrowing func withLock<C: Context & ~Copyable, R>(
        _ context: inout C, _ body: (inout ObjectState<W>, inout Spinning) -> R
    ) -> R {
        world.withLock(lock, &context) { spinning in
            // Sound: the lock is held, so this is the only access.
            unsafe state.withValue { body(&$0, &spinning) }
        }
    }

    /// Sleeps until no claim is on the slot of `page`, and nobody takes its page out. By then
    /// it may have one again, so the caller begins anew. It holds nothing but a use.
    public borrowing func waitUntilFree(_ page: UInt64, _ context: inout Sleepable) {
        wait(&context) { state in !state.slot(page).isBusy }
    }

    /// For who takes a page out: sleeps until the last reader of the leaving page is done.
    public borrowing func waitForReaders(_ page: UInt64, _ context: inout Sleepable) {
        wait(&context) { state in
            guard case .leaving(_, let readers) = state.slot(page).state else { panic("page \(page) is not leaving") }
            return readers == 0
        }
    }

    private borrowing func wait(_ context: inout Sleepable, until isDone: (borrowing ObjectState<W>) -> Bool) {
        world.sleep(on: self, &context, until: isDone)
    }
}

extension ObjectCore: WaitLock {
    public borrowing func locked(
        _ context: inout Sleepable, next: (borrowing Bool, inout Masked) -> Void,
        _ body: (inout ObjectState<W>, inout Spinning) -> Bool
    ) -> Bool {
        world.withLock(lock, &context, thenMasked: { next($0, &$1) }) { spinning in
            // Sound: the lock is held, so this is the only access.
            unsafe state.withValue { body(&$0, &spinning) }
        }
    }
}

/// What the lock of an object guards, lent by it.
public struct ObjectState<W: ObjectWorld>: Waitable, ~Copyable {
    public typealias Threads = W

    private let world: W
    /// Those who wait for a slot: one list for all of them.
    public let waiters: WaitQueue<W>
    let slots: W.Slots
    private let size: W.Plain
    private let backing: W.Plain
    private let backingOffset: W.Plain
    private let soleView: W.Plain
    private let dead: W.Plain
    /// For a file's object, what whoever offers it keeps there: the `vnode-layer` will keep
    /// the object's use of its vnode here.
    private let ownerWord: W.Plain
    public let kind: ObjectKind

    init(_ world: W, _ kind: ObjectKind, pages: UInt64) {
        self.world = world
        self.kind = kind
        waiters = WaitQueue(world)
        slots = world.makeSlots()
        size = world.makePlain("object pages", pages)
        backing = world.makePlain("backing", 0)
        backingOffset = world.makePlain("backing offset", 0)
        soleView = world.makePlain("sole view", 0)
        dead = world.makePlain("dead", 0)
        ownerWord = world.makePlain("owner", 0)
    }

    /// How many pages it has, resident or not.
    public var pages: UInt64 { size.load() }

    /// A file is made shorter here first, and its pages are taken out after that. So whoever
    /// puts a page in looks at the size under the lock.
    public mutating func setPages(_ pages: UInt64) { size.store(pages) }

    /// The file has gone: nobody gets a page of it any more.
    public var isDead: Bool { dead.load() != 0 }
    public mutating func setDead() { dead.store(1) }

    /// No page of this object can be seen through two references. Never so for a file's or a
    /// physical one, which its file or device sees too.
    public var isSoleView: Bool { soleView.load() != 0 }
    public mutating func setSoleView(_ isSole: Bool) {
        precondition(!isSole || kind == .anonymous, "an object that others see has a sole view")
        soleView.store(isSole ? 1 : 0)
    }

    public var owner: UInt64 { ownerWord.load() }
    public mutating func setOwner(_ owner: UInt64) {
        precondition(kind == .file, "only a file's object has an owner")
        ownerWord.store(owner)
    }

    // MARK: Slots

    public borrowing func slot(_ page: UInt64) -> PageSlot { slots.slot(page) }

    /// `slot` of the page, changed by `body`. Whoever waits for what it was is woken.
    public mutating func change<R>(_ page: UInt64, _ context: inout Spinning, _ body: (inout PageSlot) -> R) -> R {
        let old = slots.slot(page)
        var slot = old
        let result = body(&slot)
        if slot == old { return result }
        slots.set(page, slot)
        if old.isBusy && (!slot.isBusy || slot.hasNoReaders) { waiters.wakeAll(world, &context) }
        return result
    }

    /// The claim on an empty slot. `ENOMEM` when there is no room to note it.
    public mutating func claim(_ page: UInt64, _ context: inout Spinning) throws(Errno) {
        precondition(page < pages, "a claim beyond the end of an object")
        try slots.makePlace(page)
        change(page, &context) { $0.claim() }
    }

    /// The claim ends with the frame as the page, and the claimant reads it. False, and the
    /// claim stays, when the object has no such page by now: its size may have changed since
    /// the claim was taken. The caller still has the frame then.
    public mutating func fill(_ page: UInt64, _ frame: UInt32, _ context: inout Spinning) -> Bool {
        if page >= pages || isDead { return false }
        change(page, &context) { $0.fill(frame) }
        return true
    }

    /// Collapse: the page of `back` becomes page `page` of this one, whose slot is empty.
    /// Both locks are held, and `back` has one use. `ENOMEM`, and nothing changed.
    mutating func move(
        to page: UInt64, from back: inout ObjectState, _ backPage: UInt64, _ context: inout Spinning
    ) throws(Errno) {
        try slots.makePlace(page)
        var moved = back.slot(backPage)
        change(page, &context) { $0.move(from: &moved) }
        back.change(backPage, &context) { $0 = moved }
    }

    public borrowing func nextPage(from page: UInt64, before end: UInt64) -> UInt64? { slots.next(page, before: end) }

    /// For who empties slots in order, before it looks at `page`: gives back the places from
    /// `start` up to that of `page`, and moves `start` there. So no hold of the lock is long.
    mutating func trim(from start: inout UInt64, to page: UInt64) {
        let end = page & ~(W.Slots.together - 1)
        if end <= start { return }
        slots.trim(start..<end)
        start = end
    }
    mutating func trim(_ pages: Range<UInt64>) { slots.trim(pages) }

    // MARK: What is behind it

    public var hasBacking: Bool { backing.load() != 0 }
    /// `none` when there is none.
    public var backingObject: ObjectRef { ObjectRef(backing.load()) }
    /// Which page of the backing shows through page 0.
    public var offset: UInt64 { backingOffset.load() }

    /// Once: of a new object, or after `takeBacking`.
    public mutating func setBacking(_ use: consuming W.ObjectUse, offset: UInt64) {
        precondition(backing.load() == 0, "an object gets a second backing")
        backing.store(world.keep(use))
        backingOffset.store(offset)
    }

    /// The backing's use moves to the caller, who ends it after the lock.
    public mutating func takeBacking() -> W.ObjectUse? {
        let word = backing.load()
        if word == 0 { return nil }
        backing.store(0)
        return world.takeBack(word)
    }

    /// Lends the use of the backing. Whoever goes down the chain shares it here, under this
    /// object's lock, so that no collapse takes the backing away meanwhile.
    public mutating func withBacking<R: ~Copyable>(_ body: (borrowing W.ObjectUse) -> R) -> R? {
        let word = backing.load()
        if word == 0 { return nil }
        let use = world.takeBack(word)
        let result = body(use)
        backing.store(world.keep(use))
        return result
    }
}
