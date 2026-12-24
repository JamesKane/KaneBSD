// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Steps 1 and 5 of "From boot to zones" (docs/lld/kernel-memory.md): the EFI memory map
// becomes the machine's RAM, and its usable runs later go to the buddy lists.

/// What the map may not give out: the image and what the loader put after it, the dump
/// area, what a devicetree reserves.
public struct MemoryExclusion: BitwiseCopyable, Sendable {
    public var start: Address<Physical>
    public var bytes: UInt64
    /// False for what a devicetree marks `no-map`, which is left out of the direct map too.
    public var isRam: Bool

    public init(start: Address<Physical>, bytes: UInt64, isRam: Bool = true) {
        self.start = start
        self.bytes = bytes
        self.isRam = isRam
    }
}

/// The EFI memory map, cleaned and cut. `@frozen` lets the image take the runs out of it.
@frozen public struct BootMemory: ~Copyable {
    /// Places of the list that stay free for `MemoryRuns.take`.
    public static var spareRuns: Int { 16 }
    /// Frame numbers have 32 bits, and the last is none. This is the last whole 16 MiB.
    public static var frameLimit: UInt64 { 1 << 32 - 4096 }

    public var runs: MemoryRuns
    /// The lowest RAM, rounded down to 1 GiB.
    public let directMapBase: Address<Physical>
    /// Two pages below `lowLimit`, for starting CPUs. They are written while the loader's
    /// page tables are in use, so nobody had them. Nil when there is no such limit, or there
    /// are no two.
    public let startPages: Address<Physical>?
    /// Bytes of RAM that are beyond what the direct map and the frame numbers reach.
    public let bytesBeyond: UInt64
    /// Bytes of usable RAM that are left out because the list is full.
    public let bytesLeftOut: UInt64

    /// What a page is. Where two say something of one page, the larger one wins.
    /// `inUse` is usable once the loader's page tables are not in use any more.
    private enum Kind: UInt8 { case usable = 1, inUse, reserved, notRam }

    /// `map` is the descriptors, each `stride` bytes. Part of one at the end is ignored.
    /// Nothing below `lowLimit` is given out. `directSize` is the direct map's size.
    ///
    /// `runs` is empty, and becomes the list.
    ///
    /// `EINVAL`: the descriptors are too short. `ENOMEM`: there is no usable RAM. `ENOSPC`:
    /// the reservations alone need more runs than there is room for.
    public init(map: Span<UInt8>, stride: Int, excluding: Span<MemoryExclusion>, lowLimit: UInt64,
                directSize: UInt64, into runs: consuming MemoryRuns) throws(Errno) {
        precondition(runs.count == 0)
        guard stride >= 40 else { throw .EINVAL }
        let count = map.count / stride

        var lowest = UInt64.max
        Self.forEachRun(map, stride, count, excluding, lowLimit: 0, end: .max) { start, _, kind in
            if kind != .notRam { lowest = min(lowest, start) }
        }
        guard lowest != .max else { throw .ENOMEM }
        let base = lowest & ~(1 << 18 - 1)
        let end = base + min(directSize / 4096, Self.frameLimit)

        // Below the low limit, the highest two usable pages. Page 0 is not one of them.
        var start: UInt64?
        var reserved = 0
        var beyond: UInt64 = 0
        Self.forEachRun(map, stride, count, excluding, lowLimit: 0, end: .max, isInUseApart: true) { first, after, kind in
            guard kind == .usable, lowLimit >= 4096 else { return }
            let top = min(after, lowLimit / 4096)
            if top >= max(first, 1) + 2 { start = top - 2 }
        }
        let low = lowLimit / 4096
        Self.forEachRun(map, stride, count, excluding, lowLimit: low, end: end) { first, after, kind in
            if kind == .reserved { reserved += 1 }
        }
        guard reserved <= MemoryRuns.capacity else { throw .ENOSPC }

        var room = MemoryRuns.capacity - Self.spareRuns - reserved
        var leftOut: UInt64 = 0
        var usable: UInt64 = 0
        Self.forEachRun(map, stride, count, excluding, lowLimit: low, end: .max) { first, after, kind in
            guard kind != .notRam else { return }
            if after > end { beyond += after - max(first, end) }
            let top = min(after, end)
            guard first < top else { return }
            if kind == .usable {
                guard room > 0 else { leftOut += top - first; return }
                room -= 1
                usable += top - first
            }
            let isIn = runs.append(MemoryRun(start: Address(first * 4096), pages: top - first, isUsable: kind == .usable))
            precondition(isIn)
        }
        guard usable > 0 else { throw .ENOMEM }

        self.runs = runs
        directMapBase = Address(base * 4096)
        startPages = start.map { Address($0 * 4096) }
        bytesBeyond = beyond * 4096
        bytesLeftOut = leftOut * 4096
    }

    /// Calls `body` with each run of pages that are alike, sorted: `first`, the page after
    /// the last, and what they are. A run that is usable below `lowLimit` is reserved. No
    /// run crosses `end`. Pages that no descriptor names are in none. What is in use is
    /// usable, unless it is asked for apart.
    ///
    /// The map is not sorted and may overlap, so each step looks at all of it: there is
    /// no memory for a copy, and a firmware's map is short.
    private static func forEachRun(
        _ map: Span<UInt8>, _ stride: Int, _ count: Int, _ excluding: Span<MemoryExclusion>,
        lowLimit: UInt64, end: UInt64, isInUseApart: Bool = false, _ body: (UInt64, UInt64, Kind) -> Void
    ) {
        var at: UInt64 = 0
        var runStart: UInt64 = 0
        var runKind: Kind?
        while true {
            var next = UInt64.max
            var found: Kind?
            var excluded: Kind?
            /// Whether pages `first..<after` hold `at`. Moves `next` down to where that changes.
            func holds(_ first: UInt64, _ after: UInt64) -> Bool {
                if first >= after { return false }
                if first > at {
                    next = min(next, first)
                    return false
                }
                if after <= at { return false }
                next = min(next, after)
                return true
            }
            for index in 0..<count {
                let offset = index * stride
                let type = UInt32(truncatingIfNeeded: word(map, offset))
                let physical = word(map, offset + 8)
                let pages = word(map, offset + 24)
                let attributes = word(map, offset + 32)
                let kind = Self.kind(type, attributes)
                // A length that runs past the last address stops there.
                let (size, isLong) = pages.multipliedReportingOverflow(by: 4096)
                let (sum, isPast) = physical.addingReportingOverflow(size)
                let last = isLong || isPast ? UInt64.max : sum
                // Usable memory is rounded inwards to pages, and the rest outwards.
                let isInward = kind == .usable || kind == .inUse
                let first = isInward ? pageAfter(physical) : physical / 4096
                let after = isInward ? last / 4096 : pageAfter(last)
                if holds(first, after), kind.rawValue >= (found?.rawValue ?? 0) { found = kind }
            }
            for index in excluding.indices {
                let exclusion = excluding[index]
                guard exclusion.bytes > 0 else { continue }
                let (sum, isPast) = exclusion.start.rawValue.addingReportingOverflow(exclusion.bytes)
                let kind: Kind = exclusion.isRam ? .reserved : .notRam
                if holds(exclusion.start.rawValue / 4096, pageAfter(isPast ? .max : sum)),
                   kind.rawValue > (excluded?.rawValue ?? 0) { excluded = kind }
            }
            _ = holds(0, lowLimit)
            _ = holds(0, end)

            // An exclusion adds no RAM.
            var kind = found
            if let base = found, let excluded, excluded.rawValue > base.rawValue { kind = excluded }
            if kind == .inUse, !isInUseApart { kind = .usable }
            if kind == .usable, at < lowLimit { kind = .reserved }
            if kind != runKind || at == end {
                if let runKind, runStart < at { body(runStart, at, runKind) }
                runStart = at
                runKind = kind
            }
            if next == .max { break }
            at = next
        }
    }

    private static func pageAfter(_ address: UInt64) -> UInt64 { address / 4096 + (address & 4095 == 0 ? 0 : 1) }

    /// EFI's types (UEFI, Memory Allocation Services) and attributes.
    private static func kind(_ type: UInt32, _ attributes: UInt64) -> Kind {
        // Special-purpose, non-volatile, read-only, and the runtime services'.
        let isKept = attributes & (0x4_0000 | 0x8000 | 0x2_0000 | 1 << 63) != 0
        switch type {
        // Conventional memory.
        case 7: return isKept ? .reserved : .usable
        // The loader's and boot services'.
        case 1, 2, 3, 4: return isKept ? .reserved : .inUse
        // Runtime services', ACPI's tables and its storage, and PAL code.
        case 5, 6, 9, 10, 13: return .reserved
        // Reserved, bad, devices, persistent, not yet accepted, and what is unknown.
        default: return .notRam
        }
    }

    private static func word(_ map: Span<UInt8>, _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(map[offset + index]) << UInt64(8 * index) }
        return value
    }
}
