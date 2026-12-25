// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// An entry of a program's map (docs/lld/address-spaces.md, The parts, Fork, Stacks).

/// What `fork` does with an entry.
public enum Inheritance: UInt8, BitwiseCopyable, Sendable {
    case share, copy, none, zero
}

public enum AreaKind: UInt8, BitwiseCopyable, Sendable {
    /// What a program writes there, no other sees.
    case privateMemory
    /// What it writes there, all who map the same object see.
    case sharedMemory
    /// No access, ever.
    case guardPages
    /// Where a stack may grow to. The stack's entry begins where it ends.
    case stackGap
    case stack
}

extension PageSpan {
    /// The first address of it.
    var address: Address<UserVirtual> { Address(first << 12) }
}

/// What is at a range of pages. The map knows which.
public struct MapArea<W: ObjectWorld>: MapEntry, ~Copyable {
    private let world: W
    /// A use of an object, kept as a word; 0 when there is none yet.
    private var use: UInt64
    /// The page of the object at the entry's first page.
    public private(set) var offset: UInt64
    public var protection: Protection
    /// What `protection` may be raised to.
    public var maximum: Protection
    public var inheritance: Inheritance
    /// The object is shown, and not written: the first write makes a shadow.
    public var needsCopy: Bool
    public var kind: AreaKind
    /// Of a gap: the pages at its low end that the stack never takes.
    public var guardPages: UInt64

    public init(
        _ world: W, _ kind: AreaKind, _ protection: Protection, maximum: Protection, _ inheritance: Inheritance,
        needsCopy: Bool = false, guardPages: UInt64 = 0
    ) {
        self.world = world
        use = 0
        offset = 0
        self.kind = kind
        self.protection = protection
        self.maximum = maximum
        self.inheritance = inheritance
        self.needsCopy = needsCopy
        self.guardPages = guardPages
    }

    public var hasObject: Bool { use != 0 }
    public var object: ObjectRef { ObjectRef(use) }

    /// Another use of the object. Under the map, held in either way: the word stays as it is.
    public borrowing func shareUse() -> W.ObjectUse {
        precondition(use != 0, "an entry without an object is asked for it")
        let mine = world.takeBack(use)
        let new = world.share(mine)
        _ = world.keep(mine)
        return new
    }

    /// Only once per object: give it back with `takeUse` first.
    public mutating func setObject(_ new: consuming W.ObjectUse, offset: UInt64) {
        precondition(use == 0, "an entry gets a second object")
        use = world.keep(new)
        self.offset = offset
    }

    /// The object's use moves to the caller, who ends it.
    public mutating func takeUse() -> W.ObjectUse? {
        if use == 0 { return nil }
        let mine = world.takeBack(use)
        use = 0
        offset = 0
        return mine
    }

    /// The same entry as this one, `pages` pages further in.
    borrowing func copy(at pages: UInt64 = 0) -> MapArea {
        var new = MapArea(world, kind, protection, maximum: maximum, inheritance, needsCopy: needsCopy,
                          guardPages: guardPages)
        if use != 0 { new.setObject(shareUse(), offset: offset + pages) }
        return new
    }

    public mutating func split(after pages: UInt64) -> MapArea { copy(at: pages) }

    public borrowing func continues(into next: borrowing MapArea, after pages: UInt64) -> Bool {
        if kind != next.kind || protection != next.protection || maximum != next.maximum
            || inheritance != next.inheritance || needsCopy != next.needsCopy || guardPages != next.guardPages {
            return false
        }
        // A gap ends where its stack begins.
        if kind == .stackGap { return false }
        return use == next.use && (use == 0 || offset + pages == next.offset)
    }

    deinit {
        // Whoever can sleep takes the use out and ends it. This is for the rest: an entry
        // that was joined to its neighbour, which keeps the object, and a map that is
        // given up half made.
        if use != 0 { _ = world.takeBack(use) }
    }
}
