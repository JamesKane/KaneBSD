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
///
/// The runs are in memory of their own. In the value they would be 6 KiB, which a debug
/// build copies to the stack for each read, and the boot's stack has 16.
@safe public struct MemoryRuns: ~Copyable {
    public static var capacity: Int { 256 }
    public private(set) var count = 0
    private let runs: UnsafeMutablePointer<MemoryRun>

    /// `storage` has room for `capacity` runs, and is this list's alone while the list lives.
    @unsafe public init(in storage: UnsafeMutablePointer<MemoryRun>) {
        // Sound: only stored, and the caller vouches for it.
        unsafe runs = storage
    }

    public subscript(_ index: Int) -> MemoryRun {
        precondition(index >= 0 && index < count)
        // Sound: a run below `count` has been written.
        return unsafe runs[index]
    }

    private func set(_ index: Int, _ run: MemoryRun) {
        precondition(index >= 0 && index < Self.capacity)
        // Sound: inside the storage. A run needs no initialising.
        unsafe runs[index] = run
    }

    /// Adds a run above all that are there. One that continues the last joins it. False when
    /// there is no room.
    public mutating func append(_ run: MemoryRun) -> Bool {
        if run.pages == 0 { return true }
        if count > 0 {
            var last = self[count - 1]
            precondition(last.end <= run.start.rawValue)
            if last.end == run.start.rawValue, last.isUsable == run.isUsable {
                last.pages += run.pages
                set(count - 1, last)
                return true
            }
        }
        guard count < Self.capacity else { return false }
        set(count, run)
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
            var run = self[index]
            guard run.isUsable, run.pages >= pages else { continue }
            let start = Address<Physical>(run.end - pages * 4096)
            if index + 1 < count, !self[index + 1].isUsable, self[index + 1].start.rawValue == run.end {
                set(index + 1, MemoryRun(start: start, pages: self[index + 1].pages + pages, isUsable: false))
            } else {
                guard count < Self.capacity else { return nil }
                count += 1
                var place = count - 1
                while place > index + 1 {
                    set(place, self[place - 1])
                    place -= 1
                }
                set(index + 1, MemoryRun(start: start, pages: pages, isUsable: false))
            }
            run.pages -= pages
            set(index, run)
            if run.pages == 0 { remove(index) }
            return start
        }
        return nil
    }

    private mutating func remove(_ index: Int) {
        for place in index..<(count - 1) { set(place, self[place + 1]) }
        count -= 1
    }
}

/// Words for the boot's list.
nonisolated(unsafe) private var bootRuns = InlineArray<768, UInt64>(repeating: 0)

extension MemoryRuns {
    /// The boot's list. Once.
    @unsafe public static func ofBoot() -> MemoryRuns {
        precondition(MemoryLayout<MemoryRun>.stride * capacity == MemoryLayout<InlineArray<768, UInt64>>.size)
        // Sound: a global's address stays, it has the size that was just compared, and the
        // caller asks once.
        return unsafe MemoryRuns(in: withUnsafeMutablePointer(to: &bootRuns) {
            unsafe UnsafeMutableRawPointer($0).assumingMemoryBound(to: MemoryRun.self)
        })
    }
}
