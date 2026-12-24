// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Whole pages of RAM that are alike. `isUsable` is false for RAM that must be left alone,
/// which the direct map has all the same.
public struct MemoryRun: Equatable, BitwiseCopyable, Sendable {
    public var start: Address<Physical>
    public var pages: UInt64
    public var isUsable: Bool
    public var end: UInt64 { start.rawValue + pages * 4096 }

    @inline(__always) public init(start: Address<Physical>, pages: UInt64, isUsable: Bool) {
        self.start = start
        self.pages = pages
        self.isUsable = isUsable
    }
}

/// The machine's RAM, sorted by address. No two runs overlap. `BootMemory` makes it, the
/// final table maps all of it, and the usable runs then go to the buddy lists.
public struct MemoryRuns: ~Copyable {
    public static var capacity: Int { 256 }
    public private(set) var count = 0
    private var runs = InlineArray<256, MemoryRun>(repeating: MemoryRun(start: Address(0), pages: 0, isUsable: false))

    public init() {}

    public subscript(_ index: Int) -> MemoryRun {
        precondition(index < count)
        return runs[index]
    }

    /// Adds a run above all that are there. One that continues the last joins it. False when
    /// there is no room.
    public mutating func append(_ run: MemoryRun) -> Bool {
        if run.pages == 0 { return true }
        if count > 0 {
            let last = runs[count - 1]
            precondition(last.end <= run.start.rawValue)
            if last.end == run.start.rawValue, last.isUsable == run.isUsable {
                runs[count - 1].pages += run.pages
                return true
            }
        }
        guard count < Self.capacity else { return false }
        runs[count] = run
        count += 1
        return true
    }

    /// Takes pages for good, before there are lists to take them from, from the end of the
    /// highest usable run that has them. They stay in the list as RAM that is not usable.
    /// Nil when no run is as long, or the list is full.
    public mutating func take(pages: UInt64) -> Address<Physical>? {
        precondition(pages > 0)
        var index = count
        while index > 0 {
            index -= 1
            let run = runs[index]
            guard run.isUsable, run.pages >= pages else { continue }
            let start = Address<Physical>(run.end - pages * 4096)
            let continues = index + 1 < count && !runs[index + 1].isUsable && runs[index + 1].start.rawValue == run.end
            if continues {
                runs[index + 1].start = start
                runs[index + 1].pages += pages
            } else {
                guard count < Self.capacity else { return nil }
                var place = count
                while place > index + 1 {
                    runs[place] = runs[place - 1]
                    place -= 1
                }
                runs[index + 1] = MemoryRun(start: start, pages: pages, isUsable: false)
                count += 1
            }
            runs[index].pages -= pages
            if runs[index].pages == 0 { remove(index) }
            return start
        }
        return nil
    }

    private mutating func remove(_ index: Int) {
        for place in index..<(count - 1) { runs[place] = runs[place + 1] }
        count -= 1
    }
}
