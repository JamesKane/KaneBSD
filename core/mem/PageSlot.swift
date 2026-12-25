// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a memory object knows of one of its pages (docs/lld/address-spaces.md, The parts):
/// one word, which the object's lock guards. A step that the state does not allow is a panic
/// with that state.
///
/// Nobody who may wait keeps the lock. So a slot says that somebody is at work with it:
///
/// - *claimed*: one thread decides what this empty slot will be.
/// - *resident* with readers: the page stays as it is while they copy it or enter it into a
///   page table.
/// - *leaving*: the claim on a resident slot. No new reader comes, and those there finish.
public struct PageSlot: Equatable, BitwiseCopyable, Sendable {
    public enum State: Equatable, Sendable {
        case empty, claimed
        case resident(frame: UInt32, readers: UInt32)
        case leaving(frame: UInt32, readers: UInt32)
    }

    // The state in bits 0 and 1, the readers in 2 to 31, the frame above.
    public let rawValue: UInt64
    init(rawValue: UInt64) { self.rawValue = rawValue }

    /// 0, so that a new node of the index is one of empty slots.
    public static var empty: PageSlot { PageSlot(rawValue: 0) }
    static var readerLimit: UInt32 { 1 << 30 - 1 }

    private init(_ state: State) {
        rawValue = switch state {
        case .empty: 0
        case .claimed: 1
        case .resident(let frame, let readers): 2 | UInt64(readers) << 2 | UInt64(frame) << 32
        case .leaving(let frame, let readers): 3 | UInt64(readers) << 2 | UInt64(frame) << 32
        }
    }

    public var state: State {
        let frame = UInt32(truncatingIfNeeded: rawValue >> 32)
        let readers = UInt32(truncatingIfNeeded: rawValue) >> 2
        return switch rawValue & 3 {
        case 0: .empty
        case 1: .claimed
        case 2: .resident(frame: frame, readers: readers)
        default: .leaving(frame: frame, readers: readers)
        }
    }

    /// Whether whoever wants the page must wait for somebody.
    public var isBusy: Bool { rawValue & 1 != 0 }

    /// Whether a page that leaves may be taken out.
    var hasNoReaders: Bool {
        if case .leaving(_, 0) = state { return true }
        return false
    }

    private func refuse(_ step: StaticString) -> Never {
        switch state {
        case .empty: panic("a page slot is empty: \(step)")
        case .claimed: panic("a page slot is claimed: \(step)")
        case .resident(let frame, let readers):
            panic("a page slot has frame \(frame) and \(readers) readers: \(step)")
        case .leaving(let frame, let readers):
            panic("a page slot loses frame \(frame) and has \(readers) readers: \(step)")
        }
    }

    // MARK: The claim on an empty slot

    public mutating func claim() {
        guard state == .empty else { refuse("claim") }
        self = PageSlot(.claimed)
    }

    /// The claim ends, and the slot stays empty: the page came from below, or not at all.
    /// Whoever waits is to be woken.
    public mutating func giveUp() {
        guard state == .claimed else { refuse("give up a claim") }
        self = .empty
    }

    /// The claim ends with a page. Who made it is its first reader, until it is mapped.
    public mutating func fill(_ frame: UInt32) {
        guard state == .claimed else { refuse("fill") }
        self = PageSlot(.resident(frame: frame, readers: 1))
    }

    // MARK: Readers

    /// The frame, which stays until `endRead`.
    public mutating func read() -> UInt32 {
        guard case .resident(let frame, let readers) = state, readers < Self.readerLimit else { refuse("read") }
        self = PageSlot(.resident(frame: frame, readers: readers + 1))
        return frame
    }

    /// True when it was the last one of a page that leaves: who takes it out is to be woken.
    public mutating func endRead() -> Bool {
        switch state {
        case .resident(let frame, let readers) where readers > 0:
            self = PageSlot(.resident(frame: frame, readers: readers - 1))
            return false
        case .leaving(let frame, let readers) where readers > 0:
            self = PageSlot(.leaving(frame: frame, readers: readers - 1))
            return readers == 1
        default: refuse("end a read")
        }
    }

    // MARK: Taking a page out

    /// The caller alone takes the page out. It waits for the readers, and removes the page's
    /// mappings, before `remove`.
    public mutating func leave() -> UInt32 {
        guard case .resident(let frame, let readers) = state else { refuse("leave") }
        self = PageSlot(.leaving(frame: frame, readers: readers))
        return frame
    }

    /// The slot is empty again. Whoever waits is to be woken.
    public mutating func remove() -> UInt32 {
        guard case .leaving(let frame, 0) = state else { refuse("remove") }
        self = .empty
        return frame
    }

    // MARK: Collapse

    /// The page of the slot behind moves to this empty one in front. Nobody reads it or has a
    /// claim: both objects' locks are held, and the one behind has a single use.
    public mutating func move(from back: inout PageSlot) {
        guard state == .empty else { refuse("move a page to it") }
        guard case .resident(_, 0) = back.state else { back.refuse("move its page") }
        self = back
        back = .empty
    }
}
