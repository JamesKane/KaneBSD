// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The range lock of a vnode (docs/lld/vnode-layer.md, Open files): a `read` holds the bytes
// that it reads, shared, and a `write` those that it writes, alone, so that a write is seen
// as a whole or not at all. Written against a world, so that the model checker runs it.
//
// It takes no memory: a vnode has a few places. Who comes draws a number, gets a place in the
// order of the numbers, and then waits until no range with a lower number that is in its way
// has one. So nobody is passed by for ever, and a waiter waits only for earlier ones.

/// A part of a file, `start` included and `end` not.
public struct FileRange: Equatable, BitwiseCopyable, Sendable {
    public var start: UInt64
    public var end: UInt64
    public init(_ start: UInt64, _ end: UInt64) {
        self.start = start
        self.end = end
    }
    /// What `O_APPEND` and truncation take.
    public static var whole: FileRange { FileRange(0, .max) }

    public func overlaps(_ other: FileRange) -> Bool { start < other.end && other.start < end }
}

struct RangeSlot<W: ExecWorld>: ~Copyable {
    /// One more than the number that was drawn. 0: free.
    let ticket, start, end, isAlone: W.Plain

    init(_ world: W) {
        ticket = world.makePlain("range ticket", 0)
        start = world.makePlain("range start", 0)
        end = world.makePlain("range end", 0)
        isAlone = world.makePlain("range alone", 0)
    }
}

public struct RangeList<W: ExecWorld>: Waitable, ~Copyable {
    public typealias Threads = W
    /// How many places there are. More who come wait for one.
    public static var places: Int { 8 }

    public let waiters: WaitQueue<W>
    /// The next number to draw, and the one whose turn it is to get a place.
    let next, admitted: W.Plain
    let slots: InlineArray<8, RangeSlot<W>>
    /// How many of them are used: a model takes few.
    let count: Int

    public init(_ world: W, places: Int = 8) {
        precondition(places >= 1 && places <= 8)
        waiters = WaitQueue(world)
        next = world.makePlain("range next", 0)
        admitted = world.makePlain("range admitted", 0)
        slots = InlineArray { _ in RangeSlot(world) }
        count = places
    }

    /// How many places are taken.
    var inUse: Int {
        var taken = 0
        for index in 0..<count where slots[index].ticket.load() != 0 { taken += 1 }
        return taken
    }

    borrowing func draw() -> UInt64 {
        let ticket = next.load()
        next.store(ticket + 1)
        return ticket
    }

    /// A place for the number, if it is its turn and one is free.
    borrowing func enter(_ ticket: UInt64, _ range: FileRange, isAlone: Bool) -> Int? {
        if admitted.load() != ticket { return nil }
        for index in 0..<count where slots[index].ticket.load() == 0 {
            slots[index].ticket.store(ticket + 1)
            slots[index].start.store(range.start)
            slots[index].end.store(range.end)
            slots[index].isAlone.store(isAlone ? 1 : 0)
            admitted.store(ticket + 1)
            return index
        }
        return nil
    }

    /// Whether an earlier one, held or waiting, is in the way of the one in the place.
    borrowing func isBlocked(_ place: Int) -> Bool {
        let ticket = slots[place].ticket.load()
        let range = FileRange(slots[place].start.load(), slots[place].end.load())
        let isAlone = slots[place].isAlone.load() != 0
        for index in 0..<count where index != place {
            let other = slots[index].ticket.load()
            if other == 0 || other > ticket { continue }
            if !isAlone && slots[index].isAlone.load() == 0 { continue }
            if range.overlaps(FileRange(slots[index].start.load(), slots[index].end.load())) { return true }
        }
        return false
    }

    borrowing func free(_ place: Int) { slots[place].ticket.store(0) }
}

/// Waits until the range is the caller's, `isAlone` without any other that overlaps it, and
/// returns its place. Nothing else ends the wait, as on stock. The caller has no other range
/// of this file, or it may wait for itself.
public func lockRange<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ range: FileRange, isAlone: Bool, _ context: inout Sleepable
) -> Int where L.Value == RangeList<W> {
    var drawn: UInt64? = nil
    var place: Int? = nil
    return waitUnder(lock, world, &context, "range") { list, spinning -> Int? in
        if drawn == nil { drawn = list.draw() }
        if place == nil {
            guard let entered = list.enter(drawn!, range, isAlone: isAlone) else { return nil }
            place = entered
            // It may be the next one's turn now.
            list.waiters.wakeAll(world, &spinning)
        }
        return list.isBlocked(place!) ? nil : place
    }
}

public func unlockRange<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ place: Int, _ context: inout Sleepable
) where L.Value == RangeList<W> {
    underLock(lock, &context) { list, spinning in
        list.free(place)
        list.waiters.wakeAll(world, &spinning)
    }
}
