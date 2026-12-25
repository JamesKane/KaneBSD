// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Synchronization

/// One entry's place in a table. Another CPU, or a walker of the hardware, may read it at
/// any time, so it is read and written as one word.
@safe public struct TableSlot {
    private let word: UnsafeMutableRawPointer

    /// Eight bytes, aligned, that are an entry of a table for as long as this is used.
    // Sound: only stored, and the caller vouches for it.
    @unsafe @inline(__always) public init(at word: UnsafeMutableRawPointer) { unsafe self.word = word }

    public var entry: PageTableEntry {
        // Sound: `init`'s caller vouches for the word, which is only used as an atomic one.
        // Acquiring: pairs with the store that put a table here.
        PageTableEntry(bits: unsafe word.assumingMemoryBound(to: Atomic<UInt64>.self).pointee.load(ordering: .acquiring))
    }

    public func set(_ entry: PageTableEntry) {
        // Sound: as above. Releasing: what a new table holds is written before its address.
        unsafe word.assumingMemoryBound(to: Atomic<UInt64>.self).pointee.store(entry.bits, ordering: .releasing)
    }
}

/// Where tables are, and where new ones come from.
public protocol TableMemory {
    /// The entry at `index`, 0 to 511, of the table at `table`.
    func slot(_ table: Address<Physical>, _ index: Int) -> TableSlot
    /// Puts a new, empty table below `slot`, which was found empty. Another may have filled
    /// it since: then nothing is done. `ENOMEM`.
    mutating func addTable<Layout: PageTableLayout>(at slot: TableSlot, _ layout: Layout) throws(Errno)
}

/// Writes and reads the page tables below one root, for any layout.
///
/// The leaves of a range belong to whoever owns its addresses: they are written without a
/// lock. Tables are added by `TableMemory`, and never taken away.
///
/// An entry can also be *disabled*: bit 0, which every ISA takes for "there is a mapping",
/// is clear, and the rest says what the mapping was or will be. A range is prepared or
/// ended through it without keeping the addresses anywhere else.
///
/// An entry that `kept` made is neither: it is in the way of `map`, and `enable`, `disable`
/// and `unmap` leave it to whoever made it.
public struct PageTableWalker<Layout: PageTableLayout>: Sendable {
    public let layout: Layout
    public let root: Address<Physical>

    public init(_ layout: Layout, root: Address<Physical>) {
        self.layout = layout
        self.root = root
    }

    public struct Translation: Equatable, Sendable {
        /// Of the address that was looked up, not of the leaf's start.
        public let physical: Address<Physical>
        public let level: Int
        public let access: Access
        public let type: MemoryType
    }

    private static var enabled: UInt64 { 1 }

    /// The entry that decides for `address`: the first from the root down that is no table.
    public func find<Memory: TableMemory>(_ address: UInt64, in memory: Memory) -> (slot: TableSlot, level: Int) {
        var table = root
        var level = layout.topLevel
        while true {
            let slot = memory.slot(table, layout.index(of: address, at: level))
            guard level > 0, case .table(let below) = layout.decode(slot.entry, level: level) else { return (slot, level) }
            table = below
            level -= 1
        }
    }

    public func lookUp<Memory: TableMemory>(_ address: UInt64, in memory: Memory) -> Translation? {
        let found = find(address, in: memory)
        guard case .leaf(let at, let access, let type) = layout.decode(found.slot.entry, level: found.level) else { return nil }
        let offset = address & (layout.span(at: found.level) - 1)
        return Translation(physical: Address(at.rawValue + offset), level: found.level, access: access, type: type)
    }

    /// Maps `length` bytes, each piece with the largest leaf that fits, up to level `largest`.
    /// The addresses and the length are whole pages. `EEXIST` where something is mapped, and
    /// what `leaf` or `addTable` throws. What was mapped before an error stays.
    public func map<Memory: TableMemory>(
        _ start: UInt64, to physical: Address<Physical>, length: UInt64, _ access: Access, _ type: MemoryType,
        largest: Int = 2, _ memory: inout Memory
    ) throws(Errno) {
        precondition(start & 4095 == 0 && physical.isAligned(to: 4096) && length & 4095 == 0)
        var done: UInt64 = 0
        while done < length {
            let address = start &+ done
            let at = physical.rawValue + done
            var level = largest
            while level > 0 && !(layout.isLeafAllowed(at: level) && (address | at) & (layout.span(at: level) - 1) == 0
                && length - done >= layout.span(at: level)) {
                level -= 1
            }
            let (slot, reached) = try descend(address, to: level, &memory)
            slot.set(try layout.leaf(Address(at), level: reached, access, type))
            done += layout.span(at: reached)
        }
    }

    /// The empty slot for a leaf of `address` at `level`, or lower where a table is in the way.
    private func descend<Memory: TableMemory>(
        _ address: UInt64, to level: Int, _ memory: inout Memory
    ) throws(Errno) -> (slot: TableSlot, level: Int) {
        var table = root
        var at = layout.topLevel
        var wanted = level
        while true {
            let slot = memory.slot(table, layout.index(of: address, at: at))
            if at == wanted && slot.entry == .none { return (slot, at) }
            if at > wanted && slot.entry == .none { try memory.addTable(at: slot, layout) }
            guard at > 0, case .table(let below) = layout.decode(slot.entry, level: at) else { throw .EEXIST }
            if at == wanted { wanted -= 1 }
            table = below
            at -= 1
        }
    }

    /// Writes the leaf of one page, disabled: no CPU takes it for a mapping until `enable`.
    public func prepare<Memory: TableMemory>(
        _ address: UInt64, to physical: Address<Physical>, _ access: Access, _ type: MemoryType, _ memory: inout Memory
    ) throws(Errno) {
        let entry = try layout.leaf(physical, level: 0, access, type)
        let (slot, _) = try descend(address, to: 0, &memory)
        slot.set(PageTableEntry(bits: entry.bits & ~Self.enabled))
    }

    /// Makes the prepared leaves of the range mappings. The caller then calls `publish`.
    public func enable<Memory: TableMemory>(_ start: UInt64, length: UInt64, in memory: Memory) {
        forEachLeaf(start, length: length, in: memory) { slot, _ in
            slot.set(PageTableEntry(bits: slot.entry.bits | Self.enabled))
        }
    }

    /// Takes the mappings of the range away, and keeps what they were. CPUs may still have them.
    public func disable<Memory: TableMemory>(_ start: UInt64, length: UInt64, in memory: Memory) {
        forEachLeaf(start, length: length, in: memory) { slot, _ in
            slot.set(PageTableEntry(bits: slot.entry.bits & ~Self.enabled))
        }
    }

    /// Empties the leaves of the range, disabled or not, and gives `body` what each one mapped.
    public func unmap<Memory: TableMemory>(
        _ start: UInt64, length: UInt64, in memory: Memory, _ body: (Address<Physical>) -> Void = { _ in }
    ) {
        forEachLeaf(start, length: length, in: memory) { slot, level in
            let enabled = PageTableEntry(bits: slot.entry.bits | Self.enabled)
            guard case .leaf(let at, _, _) = layout.decode(enabled, level: level) else { return }
            slot.set(.none)
            body(at)
        }
    }

    /// The slots of the range that are not empty. A large leaf must lie in the range as a whole.
    private func forEachLeaf<Memory: TableMemory>(
        _ start: UInt64, length: UInt64, in memory: Memory, _ body: (TableSlot, Int) -> Void
    ) {
        var done: UInt64 = 0
        while done < length {
            let address = start &+ done
            let (slot, level) = find(address, in: memory)
            let span = layout.span(at: level)
            let offset = address & (span - 1)
            let isKept = if case .kept = layout.decode(slot.entry, level: level) { true } else { false }
            if slot.entry != .none && !isKept {
                precondition(offset == 0 && length - done >= span)
                body(slot, level)
            }
            done += span - offset
        }
    }
}
