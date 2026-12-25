// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The order of locks, and what is held (docs/lld/threads.md, Lock order).

// MARK: Locks that spin, for each CPU

/// Which spin locks one CPU holds, by rank. Ranks are even.
public struct HeldRanks: Sendable {
    /// Bit n: one of rank 2n.
    private var ranks: UInt64 = 0
    /// Whether two are held of the ranks that allow it.
    private var twoRunQueues = false
    private var twoMemoryObjects = false

    public init() {}

    /// Nil when the lock may be taken, and then it is noted. Else the rank that forbids it.
    public mutating func take(_ rank: UInt8) -> UInt8? {
        let bit: UInt64 = 1 << UInt64(rank / 2)
        if ranks >= bit {
            let highest = UInt8(truncatingIfNeeded: (63 - ranks.leadingZeroBitCount) * 2)
            // Whoever takes the second one sees to the order of the two.
            if highest == rank, rank == LockRank.runQueue.rawValue, !twoRunQueues {
                twoRunQueues = true
                return nil
            }
            if highest == rank, rank == LockRank.memoryObject.rawValue, !twoMemoryObjects {
                twoMemoryObjects = true
                return nil
            }
            return highest
        }
        ranks |= bit
        return nil
    }

    public mutating func release(_ rank: UInt8) {
        if rank == LockRank.runQueue.rawValue, twoRunQueues {
            twoRunQueues = false
        } else if rank == LockRank.memoryObject.rawValue, twoMemoryObjects {
            twoMemoryObjects = false
        } else {
            ranks &= ~(1 << UInt64(rank / 2))
        }
    }
}

// MARK: What sleeps, for each thread

/// What a thread may hold while it sleeps, in the order in which it is taken. Whoever waits
/// for one holds nothing of a later kind.
public enum SleepOrder: UInt8, Sendable {
    /// The offset of an open file.
    case offset = 1
    case range
    /// From here on no memory of a program is touched.
    case mounts
    case writeSection
    case renames
    /// Several, in the order that the vnode layer has for them.
    case vnode
    /// A filesystem's own. Several, in its own order.
    case filesystem
    /// The map of an address space.
    case spaceMap

    var allowsSeveral: Bool { self == .vnode || self == .filesystem }
}

/// What one thread holds. Only the thread itself uses it.
public struct HeldLocks: Sendable {
    public static var capacity: Int { 16 }

    private var numbers = InlineArray<16, UInt64>(repeating: 0)
    private var orders = InlineArray<16, UInt8>(repeating: 0)
    /// How many of `numbers` there are.
    public private(set) var count = 0
    /// Locks without an order. Each is held alone, so they need no numbers.
    private var unordered = 0

    public init() {}

    public var isEmpty: Bool { count == 0 && unordered == 0 }

    public mutating func noteUnordered() { unordered += 1 }
    /// False when none was held.
    public mutating func releaseUnordered() -> Bool {
        if unordered == 0 { return false }
        unordered -= 1
        return true
    }

    public enum Refusal: Equatable, Sendable {
        case takenTwice
        /// A lock without an order is held.
        case unordered
        /// Something later is held.
        case order(held: SleepOrder)
        case tooMany
    }

    /// Before the thread waits for it. Nil when it may, and then it is noted. `number` tells
    /// it from others: the lock's address.
    public mutating func take(_ order: SleepOrder, _ number: UInt64) -> Refusal? {
        if unordered != 0 { return .unordered }
        for index in 0..<count where orders[index] > order.rawValue
            || orders[index] == order.rawValue && numbers[index] != number && !order.allowsSeveral {
            return .order(held: SleepOrder(rawValue: orders[index])!)
        }
        return note(order, number)
    }

    /// For what was had without waiting: that may be in any order.
    public mutating func note(_ order: SleepOrder, _ number: UInt64) -> Refusal? {
        if holds(number) { return .takenTwice }
        if count == Self.capacity { return .tooMany }
        numbers[count] = number
        orders[count] = order.rawValue
        count += 1
        return nil
    }

    /// False when it was not held.
    public mutating func release(_ number: UInt64) -> Bool {
        // The last taken is mostly the first released.
        var index = count - 1
        while index >= 0, numbers[index] != number { index -= 1 }
        if index < 0 { return false }
        count -= 1
        while index < count {
            numbers[index] = numbers[index + 1]
            orders[index] = orders[index + 1]
            index += 1
        }
        return true
    }

    public func holds(_ number: UInt64) -> Bool {
        for index in 0..<count where numbers[index] == number { return true }
        return false
    }

    /// Whether a program's memory may be touched, which can fault: nothing that a fault may
    /// need is held. So a file's offset and a range of it, and nothing later or unordered.
    public var allowsProgramMemory: Bool { unordered == 0 && !holds(from: .mounts) }

    /// Whether it holds something of this kind or a later one.
    public func holds(from order: SleepOrder) -> Bool {
        for index in 0..<count where orders[index] >= order.rawValue { return true }
        return false
    }

    public func count(of order: SleepOrder) -> Int {
        var found = 0
        for index in 0..<count where orders[index] == order.rawValue { found += 1 }
        return found
    }
}

#if hasFeature(Embedded)
/// What the running thread holds.
public func heldLocks() -> HeldLocks { withHeldLocks { $0 } }

private func withHeldLocks<R>(_ body: (inout HeldLocks) -> R) -> R {
    // Sound: the running thread's own, which nothing else uses, not even its interrupts.
    unsafe KernelWorld().thread(KernelWorld().currentThread()).pointee.held.withValue(body)
}

/// Notes what the running thread is about to wait for. A panic when the order forbids it.
public func willTake(_ order: SleepOrder, _ number: UInt64) {
    guard let refusal = withHeldLocks({ $0.take(order, number) }) else { return }
    refuse(refusal, order, number)
}

/// Notes what the running thread got without waiting.
public func hasTaken(_ order: SleepOrder, _ number: UInt64) {
    guard let refusal = withHeldLocks({ $0.note(order, number) }) else { return }
    refuse(refusal, order, number)
}

public func hasReleased(_ number: UInt64) {
    if !withHeldLocks({ $0.release(number) }) { panic("lock order: what is at \(hex: number) is released, and was not held") }
}

/// The same three for a lock that may have no order.
func willTake(_ order: SleepOrder?, _ number: UInt64) {
    if let order { return willTake(order, number) }
    // Before there are threads, nothing waits.
    if KernelWorld().currentThread() != .none { withHeldLocks { $0.noteUnordered() } }
}

func hasTaken(_ order: SleepOrder?, _ number: UInt64) {
    if let order { hasTaken(order, number) } else { willTake(order, number) }
}

func hasReleased(_ order: SleepOrder?, _ number: UInt64) {
    if order != nil { return hasReleased(number) }
    if KernelWorld().currentThread() == .none { return }
    if !withHeldLocks({ $0.releaseUnordered() }) { panic("lock order: what is at \(hex: number) is released, and was not held") }
}

private func refuse(_ refusal: HeldLocks.Refusal, _ order: SleepOrder, _ number: UInt64) -> Never {
    switch refusal {
    case .takenTwice: panic("lock order: what is at \(hex: number) is taken twice by one thread")
    case .unordered: panic("lock order: a thread waits for \(name(order)) while it holds a lock without an order")
    case .order(let held): panic("lock order: a thread waits for \(name(order)) while it holds \(name(held))")
    case .tooMany: panic("lock order: a thread holds more than \(HeldLocks.capacity) locks that sleep")
    }
}

private func name(_ order: SleepOrder) -> StaticString {
    switch order {
    case .offset: "a file's offset"
    case .range: "a range of a file"
    case .mounts: "the list of mounts"
    case .writeSection: "a write section"
    case .renames: "a mount's renames"
    case .vnode: "a vnode"
    case .filesystem: "a filesystem's lock"
    case .spaceMap: "an address space's map"
    }
}
#endif
