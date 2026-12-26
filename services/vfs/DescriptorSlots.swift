// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The slots of a descriptor table (docs/lld/vnode-layer.md, Open files), without what is in
// them, so that the host's tests run it. All of it is used under the table's lock, but for
// `room`: memory is taken with no lock held.

/// A number that a program knows an open file by.
public struct Descriptor: Equatable, BitwiseCopyable, Sendable {
    public let rawValue: Int32
    public init(_ rawValue: Int32) { self.rawValue = rawValue }
}

/// Numbered places, each empty or with one thing in it.
public struct SlotTable<Payload: ~Copyable>: ~Copyable {
    private var places: Table<Payload?>
    /// Every place below it is taken.
    private var firstFree = 0

    /// Without any place, and so without memory. `ENOMEM`.
    public init() throws(Errno) { places = try Table(capacity: 0) }

    public var capacity: Int { places.count }

    /// Empty places, to take the place of these. `ENOMEM`.
    public static func room(_ capacity: Int) throws(Errno) -> Table<Payload?> {
        var places: Table<Payload?> = try Table(capacity: capacity)
        for _ in 0..<capacity { try places.append(nil) }
        return places
    }

    /// How large a table to ask for, so that `index` is in it: twice as large as now at least,
    /// and no larger than `limit` allows, which `index` is below.
    public borrowing func grown(toHold index: Int, limit: Int) -> Int {
        max(min(max(capacity * 2, 20), limit), index + 1)
    }

    /// Moves everything into `larger`, and returns what is empty by then, which the caller
    /// ends with no lock held. One that is not larger is returned as it is.
    public mutating func adopt(_ larger: consuming Table<Payload?>) -> Table<Payload?> {
        var larger = larger
        if larger.count <= places.count { return larger }
        for index in 0..<places.count { swap(&places[index], &larger[index]) }
        swap(&places, &larger)
        return larger
    }

    public borrowing func isTaken(_ index: Int) -> Bool {
        if index < 0 || index >= capacity { return false }
        switch places[index] {
        case .some: return true
        case .none: return false
        }
    }

    /// The lowest empty place from `minimum` on. It may be beyond the last one that there is.
    public borrowing func lowestFree(from minimum: Int) -> Int {
        var index = max(minimum, firstFree)
        while isTaken(index) { index += 1 }
        return index
    }

    /// The lowest place from `minimum` on that has something.
    public borrowing func nextTaken(from minimum: Int) -> Int? {
        var index = max(minimum, 0)
        while index < capacity {
            if isTaken(index) { return index }
            index += 1
        }
        return nil
    }

    /// Returns what was there. `index` is below `capacity`.
    public mutating func put(_ payload: consuming Payload, at index: Int) -> Payload? {
        var new: Payload? = consume payload
        swap(&places[index], &new)
        if index == firstFree { firstFree += 1 }
        return new
    }

    public mutating func take(_ index: Int) -> Payload? {
        if !isTaken(index) { return nil }
        var old: Payload? = nil
        swap(&places[index], &old)
        firstFree = min(firstFree, index)
        return old
    }

    /// Nil, and `body` has not run, for an empty place.
    public borrowing func with<R: ~Copyable>(_ index: Int, _ body: (borrowing Payload) -> R) -> R? {
        if index < 0 || index >= capacity { return nil }
        switch places[index] {
        case .some(let payload): return body(payload)
        case .none: return nil
        }
    }

    /// The same, to change it.
    public mutating func change<R: ~Copyable>(_ index: Int, _ body: (inout Payload) -> R) -> R? {
        if index < 0 || index >= capacity { return nil }
        var taken: Payload? = nil
        swap(&places[index], &taken)
        guard var payload = taken.take() else { return nil }
        let result = body(&payload)
        taken = consume payload
        swap(&places[index], &taken)
        return result
    }
}

// MARK: Look-up and close

/// What a descriptor table's lock guards.
public struct Slots<Payload: ~Copyable>: ~Copyable {
    var table: SlotTable<Payload>
    init(table: consuming SlotTable<Payload>) { self.table = table }
}

// The two steps that race, written against a lock, so that the model checker runs them: what
// is in a slot is found and used under the lock, and it is ended only when no look-up finds
// it any more.

/// Lends what is in the slot, under the lock: `body` adds a use of the file, which so cannot
/// end in between. Nil for an empty slot, and then `body` has not run.
func lookUpSlot<L: WaitLock & ~Copyable, Payload: ~Copyable, R: ~Copyable>(
    _ lock: borrowing L, _ index: Int, _ context: inout Sleepable, _ body: (borrowing Payload) -> R
) -> R? where L.Value == Slots<Payload> {
    underLock(lock, &context) { slots, _ in slots.table.with(index, body) }
}

/// Takes the slot out, and only then ends what was in it, with no lock held. False for an
/// empty slot.
func closeSlot<L: WaitLock & ~Copyable, Payload: ~Copyable>(
    _ lock: borrowing L, _ index: Int, _ context: inout Sleepable,
    _ end: (consuming Payload, inout Sleepable) -> Void
) -> Bool where L.Value == Slots<Payload> {
    let found: Payload? = underLock(lock, &context) { slots, _ in slots.table.take(index) }
    guard let payload = consume found else { return false }
    end(payload, &context)
    return true
}
