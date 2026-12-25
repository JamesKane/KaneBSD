// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation

// The entries of one program's page tables, by page number (docs/lld/address-spaces.md, The
// page tables). Whoever uses them holds the space's `tables` lock.

/// What a program's page has, with a frame named by its number.
public enum SpaceEntry: Equatable, Sendable {
    case none
    /// No mapping, but the number of the frame that was mapped, until a shoot-down is over.
    case kept(UInt32)
    case page(UInt32, Protection, MemoryType)
}

/// The tables of one space: the checker's are its words, and `LayoutTables` are real ones.
public protocol EntryTables: ~Copyable {
    var root: Address<Physical> { get }
    /// Makes the tables that the entry of `page` needs. `ENOMEM`; what was made stays.
    func makePlace(_ page: UInt64) throws(Errno)
    func entry(_ page: UInt64) -> SpaceEntry
    /// `page` has a place. `EINVAL` and `EOPNOTSUPP` as `userLeaf`, and nothing is changed.
    func map(_ page: UInt64, _ frame: UInt32, _ protection: Protection, _ type: MemoryType) throws(Errno)
    /// `page` has a place, here and in `clear`.
    func keep(_ page: UInt64, _ frame: UInt32)
    func clear(_ page: UInt64)
    /// The first page from `page` on, below `end`, whose entry is not `none`.
    func next(_ page: UInt64, before end: UInt64) -> UInt64?
    /// The first page from `page` on whose entry has a place, or `end`. It reads few entries,
    /// however large the range is.
    func firstPlace(_ page: UInt64, before end: UInt64) -> UInt64
    /// The number of pages of a program's half.
    var pageLimit: UInt64 { get }
    /// Gives back some of the tables, in a time that has a bound. True: that was the last, the
    /// root. Nothing else is used after the first call.
    func freeSome() -> Bool
}

/// Where a program's tables are, and how its frames are numbered.
public protocol ProgramTableMemory {
    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot
    /// A table of zeros, which every walker sees before it can see its address. `ENOMEM`.
    func takeTable() throws(Errno) -> Address<Physical>
    func giveTable(_ table: Address<Physical>)
    func address(ofFrame frame: UInt32) -> Address<Physical>
    func frame(at address: Address<Physical>) -> UInt32
}

/// Tables as one ISA writes them. They are added as they are needed, and freed only with the
/// space, so no walker ever finds one gone.
public struct LayoutTables<Layout: PageTableLayout, Memory: ProgramTableMemory>: EntryTables, ~Copyable {
    private let layout: Layout
    private let memory: Memory
    public let root: Address<Physical>

    /// A new root, with the kernel's half of `kernelRoot`, whose slots never change. `ENOMEM`.
    public init(_ layout: Layout, _ memory: Memory, kernelRoot: Address<Physical>) throws(Errno) {
        self.layout = layout
        self.memory = memory
        root = try memory.takeTable()
        for index in layout.kernelRootSlots { memory.slot(root, index).set(memory.slot(kernelRoot, index).entry) }
    }

    public var pageLimit: UInt64 {
        let slots = layout.kernelRootSlots.isEmpty ? 512 : layout.kernelRootSlots.lowerBound
        return UInt64(slots) << (9 * UInt64(layout.topLevel))
    }

    /// The entry that decides for `page`: of level 0, or an empty one above, where a table is
    /// missing.
    private func find(_ page: UInt64) -> (slot: TableSlot, level: Int) {
        precondition(page < pageLimit, "a page beyond the program's half")
        var table = root
        var level = layout.topLevel
        while true {
            let slot = memory.slot(table, layout.index(of: page << 12, at: level))
            guard level > 0, case .table(let below) = layout.decode(slot.entry, level: level) else { return (slot, level) }
            table = below
            level -= 1
        }
    }

    public func makePlace(_ page: UInt64) throws(Errno) {
        while true {
            let found = find(page)
            if found.level == 0 { return }
            found.slot.set(layout.table(try memory.takeTable()))
        }
    }

    private func leafSlot(_ page: UInt64) -> TableSlot {
        let found = find(page)
        precondition(found.level == 0, "a program's page has no table")
        return found.slot
    }

    public func entry(_ page: UInt64) -> SpaceEntry {
        let found = find(page)
        if found.level != 0 { return .none }
        return switch layout.decodeUser(found.slot.entry) {
        case .none: .none
        case .kept(let at): .kept(memory.frame(at: at))
        case .page(let leaf): .page(memory.frame(at: leaf.physical), leaf.protection, leaf.type)
        }
    }

    public func map(_ page: UInt64, _ frame: UInt32, _ protection: Protection, _ type: MemoryType) throws(Errno) {
        let slot = leafSlot(page)
        slot.set(try layout.userLeaf(memory.address(ofFrame: frame), protection, type))
    }

    public func keep(_ page: UInt64, _ frame: UInt32) { leafSlot(page).set(layout.kept(memory.address(ofFrame: frame))) }
    public func clear(_ page: UInt64) { leafSlot(page).set(.none) }

    public func next(_ page: UInt64, before end: UInt64) -> UInt64? {
        var at = page
        while at < end {
            let found = find(at)
            if found.level == 0 {
                if layout.decodeUser(found.slot.entry) != .none { return at }
                at += 1
            } else {
                // Nothing is under this entry: on to what is after its span.
                at = (at | (1 << (9 * UInt64(found.level)) - 1)) + 1
            }
        }
        return nil
    }

    // A table above the lowest has at least one below it, so few empty ones are passed.
    public func firstPlace(_ page: UInt64, before end: UInt64) -> UInt64 {
        var at = page
        while at < end {
            let level = find(at).level
            if level == 0 { return at }
            at = (at | (1 << (9 * UInt64(level)) - 1)) + 1
        }
        return end
    }

    /// At most one table of level 1 and what is under it: a gigabyte's.
    public func freeSome() -> Bool { freeSome(root, at: layout.topLevel) }

    /// True: the table itself is given back.
    private func freeSome(_ table: Address<Physical>, at level: Int) -> Bool {
        for index in 0..<512 where !(level == layout.topLevel && layout.kernelRootSlots.contains(index)) {
            let slot = memory.slot(table, index)
            guard case .table(let below) = layout.decode(slot.entry, level: level) else { continue }
            if level == 1 {
                memory.giveTable(below)
                slot.set(.none)
            } else {
                if freeSome(below, at: level - 1) { slot.set(.none) }
                return false
            }
        }
        memory.giveTable(table)
        return true
    }
}
