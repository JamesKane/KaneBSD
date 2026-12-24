// SPDX-License-Identifier: BSD-2-Clause

/// Where a `Buddy` keeps what it knows of each block: a record for every unit. A block is
/// named by its first unit.
public protocol BuddyStore: ~Copyable {
    /// The order of the free block that begins at this unit. Nil if none does, also when the
    /// unit is inside a larger free block, in use, or not there at all.
    func freeOrder(_ unit: UInt32) -> UInt8?
    /// Nil: the block stops being free.
    func setFreeOrder(_ unit: UInt32, _ order: UInt8?)

    /// Links of the free lists. They mean something only while the block is free.
    func next(_ unit: UInt32) -> UInt32
    func setNext(_ unit: UInt32, _ to: UInt32)
    func previous(_ unit: UInt32) -> UInt32
    func setPrevious(_ unit: UInt32, _ to: UInt32)
}

/// Hands out blocks of 2^order units, aligned to their size. Two free halves of a block
/// join as soon as both are free. For physical frames, and for addresses.
///
/// Whoever owns it guards it, records included.
public struct Buddy<Store: BuddyStore & ~Copyable>: ~Copyable {
    /// No unit: the end of a list.
    public static var none: UInt32 { .max }
    public static var orderLimit: Int { 24 }

    public let store: Store
    public let largestOrder: UInt8
    public private(set) var freeUnits: UInt64 = 0
    private var heads = InlineArray<24, UInt32>(repeating: .max)

    /// `store` has a record for every unit of each block of the largest order that has any
    /// unit in use.
    public init(_ store: consuming Store, largestOrder: UInt8) {
        precondition(Int(largestOrder) < Self.orderLimit)
        self.store = store
        self.largestOrder = largestOrder
    }

    /// Nil when there is no block as large.
    public mutating func take(_ order: UInt8) -> UInt32? {
        guard order <= largestOrder else { return nil }
        var found = order
        while heads[Int(found)] == Self.none {
            if found == largestOrder { return nil }
            found += 1
        }
        let unit = heads[Int(found)]
        unlink(unit, found)
        store.setFreeOrder(unit, nil)
        // The upper half goes back, until what is left has the size that was asked for.
        while found > order {
            found -= 1
            insert(unit + 1 << UInt32(found), found)
        }
        freeUnits -= 1 << UInt64(order)
        return unit
    }

    /// The block is aligned to its size, and is not free. It may be a part of one that was
    /// taken, and may be new.
    public mutating func give(_ unit: UInt32, _ order: UInt8) {
        precondition(order <= largestOrder && unit & (1 << UInt32(order) - 1) == 0)
        freeUnits += 1 << UInt64(order)
        var unit = unit, order = order
        while order < largestOrder {
            let other = unit ^ 1 << UInt32(order)
            guard store.freeOrder(other) == order else { break }
            unlink(other, order)
            store.setFreeOrder(other, nil)
            unit = min(unit, other)
            order += 1
        }
        insert(unit, order)
    }

    /// Gives a run of units that need not be aligned, in the largest blocks that fit.
    public mutating func give(from start: UInt32, count: UInt32) {
        var unit = start, left = count
        while left > 0 {
            var order = min(UInt8(31 - left.leadingZeroBitCount), largestOrder)
            if unit != 0 { order = min(order, UInt8(unit.trailingZeroBitCount)) }
            give(unit, order)
            unit += 1 << UInt32(order)
            left -= 1 << UInt32(order)
        }
    }

    private mutating func insert(_ unit: UInt32, _ order: UInt8) {
        let head = heads[Int(order)]
        store.setFreeOrder(unit, order)
        store.setPrevious(unit, Self.none)
        store.setNext(unit, head)
        if head != Self.none { store.setPrevious(head, unit) }
        heads[Int(order)] = unit
    }

    private mutating func unlink(_ unit: UInt32, _ order: UInt8) {
        let next = store.next(unit), previous = store.previous(unit)
        if next != Self.none { store.setPrevious(next, previous) }
        if previous == Self.none { heads[Int(order)] = next } else { store.setNext(previous, next) }
    }
}
