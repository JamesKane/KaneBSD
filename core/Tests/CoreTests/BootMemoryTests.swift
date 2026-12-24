// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Testing

typealias MapEntry = (type: UInt32, start: UInt64, pages: UInt64, attributes: UInt64)

/// QEMU's descriptors are 48 bytes apart.
private func bytes(_ map: [MapEntry], stride: Int = 48) -> [UInt8] {
    var bytes: [UInt8] = []
    for entry in map {
        var descriptor = [UInt8](repeating: 0, count: max(stride, 40))
        for (offset, value) in [(0, UInt64(entry.type)), (8, entry.start), (24, entry.pages), (32, entry.attributes)] {
            for index in 0..<8 { descriptor[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
        }
        bytes += descriptor.prefix(stride)
    }
    return bytes
}

private struct Result {
    var runs: [MemoryRun]
    var base: UInt64
    var startPages: UInt64?
    var beyond: UInt64
    var leftOut: UInt64

    var usablePages: UInt64 { runs.filter(\.isUsable).reduce(0) { $0 + $1.pages } }
}

private func clean(_ map: [UInt8], stride: Int = 48, excluding: [MemoryExclusion] = [], lowLimit: UInt64 = 0,
                   directSize: UInt64 = 64 << 40) throws(Errno) -> Result {
    let memory = try BootMemory(map: map.span, stride: stride, excluding: excluding.span, lowLimit: lowLimit,
                                directSize: directSize, into: emptyRuns())
    var runs: [MemoryRun] = []
    for index in 0..<memory.runs.count { runs.append(memory.runs[index]) }
    return Result(runs: runs, base: memory.directMapBase.rawValue, startPages: memory.startPages?.rawValue,
                  beyond: memory.bytesBeyond, leftOut: memory.bytesLeftOut)
}

private func run(_ page: UInt64, _ pages: UInt64, _ isUsable: Bool = true) -> MemoryRun {
    MemoryRun(start: Address(page * 4096), pages: pages, isUsable: isUsable)
}

private func entry(_ type: UInt32, page: UInt64, _ pages: UInt64, _ attributes: UInt64 = 0xf) -> MapEntry {
    (type, page * 4096, pages, attributes)
}

/// So that a failure comes again.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ state >> 31) &* 0x9e37_79b9_7f4a_7c15
    }
}

@Suite struct BootMemoryTests {
    /// The maps have no overlaps, so what is usable is the sum of the usable descriptors.
    @Test(arguments: [(amd64Map, UInt64(1 << 20), UInt64(0)), (arm64Map, 0, 0x4000_0000), (riscv64Map, 0, 0x8000_0000)])
    func qemuMaps(_ map: [MapEntry], _ lowLimit: UInt64, _ base: UInt64) throws {
        // The image and what the loader put after it: 8 MiB of the loader's data.
        let data = try #require(map.first { $0.type == 2 && $0.pages >= 2048 })
        let image = MemoryExclusion(start: Address(data.start), bytes: 2048 * 4096)
        let result = try clean(bytes(map), excluding: [image], lowLimit: lowLimit)
        var expected: UInt64 = 0
        for entry in map where [1, 2, 3, 4, 7].contains(entry.type) {
            let end = entry.start + entry.pages * 4096
            if end > lowLimit { expected += (end - max(entry.start, lowLimit)) / 4096 }
        }
        #expect(result.usablePages == expected - 2048)
        #expect(result.base == base && result.beyond == 0 && result.leftOut == 0)
        #expect((result.startPages != nil) == (lowLimit > 0))
        if let pages = result.startPages {
            #expect(pages > 0 && pages + 8192 <= lowLimit)
            #expect(map.contains { $0.type == 7 && $0.start <= pages && pages + 8192 <= $0.start + $0.pages * 4096 })
        }
        var end: UInt64 = 0
        for part in result.runs {
            #expect(part.start.rawValue >= end && part.pages > 0)
            end = part.end
            // Devices and reserved ranges are not RAM.
            for entry in map where [0, 11].contains(entry.type) {
                #expect(part.end <= entry.start || part.start.rawValue >= entry.start + entry.pages * 4096)
            }
        }
        // The image is RAM, and not usable.
        #expect(result.runs.contains { !$0.isUsable && $0.start.rawValue <= data.start && $0.end >= data.start + 2048 * 4096 })
    }

    @Test func startPagesWereNobodys() throws {
        // The loader's memory is usable, but its page tables may be there.
        let map = bytes([entry(7, page: 0, 20), entry(2, page: 20, 30), entry(3, page: 60, 1), entry(7, page: 61, 1), entry(7, page: 300, 9)])
        #expect(try clean(map, lowLimit: 1 << 20).startPages == 18 * 4096)
    }

    @Test func unsortedAndJoined() throws {
        let result = try clean(bytes([entry(7, page: 20, 5), entry(9, page: 10, 2), entry(4, page: 12, 8), entry(1, page: 40, 1)]))
        #expect(result.runs == [run(10, 2, false), run(12, 13), run(40, 1)])
        #expect(result.base == 0)
    }

    @Test func theMoreRestrictiveTypeWins() throws {
        let result = try clean(bytes([
            entry(7, page: 0, 100), entry(9, page: 10, 10), entry(0, page: 15, 10), entry(7, page: 18, 4), entry(11, page: 200, 5),
        ]))
        #expect(result.runs == [run(0, 10), run(10, 5, false), run(25, 75)])
    }

    @Test(arguments: [UInt64(0x4_0000), 0x8000, 0x2_0000, 1 << 63]) func specialMemoryIsNotGivenOut(_ attribute: UInt64) throws {
        let result = try clean(bytes([entry(7, page: 0, 4), entry(7, page: 4, 4, 0xf | attribute)]))
        #expect(result.runs == [run(0, 4), run(4, 4, false)])
    }

    @Test func exclusionsAddNoRam() throws {
        let result = try clean(bytes([entry(7, page: 256, 100)]), excluding: [
            // Partly outside the RAM, and not on page boundaries.
            MemoryExclusion(start: Address(0), bytes: 257 * 4096 - 1),
            MemoryExclusion(start: Address(300 * 4096 + 1), bytes: 1, isRam: false),
            MemoryExclusion(start: Address(355 * 4096), bytes: .max),
            MemoryExclusion(start: Address(320 * 4096), bytes: 0),
        ])
        #expect(result.runs == [run(256, 1, false), run(257, 43), run(301, 54), run(355, 1, false)])
    }

    @Test func partsOfPagesAreNotGivenOut() throws {
        let map: [MapEntry] = [(7, 0x1800, 4, 0), (9, 0x8800, 1, 0), (7, 0x7000, 4, 0)]
        let result = try clean(bytes(map))
        #expect(result.runs == [run(2, 3), run(7, 1), run(8, 2, false), run(10, 1)])
    }

    @Test func truncatedAndTiny() throws {
        var map = bytes([entry(7, page: 1, 1), entry(7, page: 5, 1)])
        map.removeLast()
        #expect(try clean(map).runs == [run(1, 1)])
        // The shortest descriptor.
        #expect(try clean(bytes([entry(7, page: 3, 2)], stride: 40), stride: 40).runs == [run(3, 2)])
        for stride in [0, 8, 39] { #expect(throws: Errno.EINVAL) { try clean(map, stride: stride) } }
        for empty in [[], [UInt8](repeating: 0, count: 20), bytes([entry(11, page: 0, 8)]), bytes([entry(7, page: 0, 0)])] {
            #expect(throws: Errno.ENOMEM) { try clean(empty) }
        }
        // All of it reserved.
        #expect(throws: Errno.ENOMEM) { try clean(bytes([entry(5, page: 0, 8)])) }
    }

    @Test func lengthsThatDoNotFit() throws {
        let result = try clean(bytes([entry(7, page: 16, 16), (7, 0xffff_ffff_ffff_f000, .max, 0), (0, 64 * 4096, .max, 0)]))
        #expect(result.runs == [run(16, 16)])
    }

    @Test func whatIsBeyondTheDirectMapIsCounted() throws {
        let gib: UInt64 = 1 << 18
        let result = try clean(bytes([entry(7, page: gib + 8, 8), entry(7, page: 3 * gib - 4, 8), entry(7, page: 9 * gib, 2)]),
                               directSize: 2 << 30)
        #expect(result.base == 1 << 30)
        #expect(result.runs == [run(gib + 8, 8), run(3 * gib - 4, 4)])
        #expect(result.beyond == 6 * 4096)
        // Frame numbers end before 16 TiB, whatever the direct map holds.
        let far = try clean(bytes([entry(7, page: 0, 1), entry(7, page: 1 << 32, 1)]), directSize: 64 << 40)
        #expect(far.runs == [run(0, 1)] && far.beyond == 4096)
    }

    @Test func aFullListLeavesOutUsableRunsOnly() throws {
        var map: [MapEntry] = []
        for index in 0..<300 {
            map.append(entry(7, page: UInt64(index) * 8, 2))
            if index % 3 == 0 { map.append(entry(9, page: UInt64(index) * 8 + 4, 1)) }
        }
        let result = try clean(bytes(map))
        #expect(result.runs.count == MemoryRuns.capacity - BootMemory.spareRuns)
        #expect(result.runs.filter { !$0.isUsable }.count == 100)
        #expect(result.leftOut == UInt64(300 - (result.runs.count - 100)) * 2 * 4096)
        let reservations = (0..<257).map { entry(9, page: UInt64($0) * 2, 1) } + [entry(7, page: 10_000, 1)]
        #expect(throws: Errno.ENOSPC) { try clean(bytes(reservations)) }
    }

    /// Against a model that looks at each page by itself.
    @Test(arguments: 1...200) func randomOverlaps(_ seed: UInt64) {
        var numbers = Numbers(state: seed)
        var map: [MapEntry] = []
        var excluded: [MemoryExclusion] = []
        for _ in 0..<Int.random(in: 1...12, using: &numbers) {
            let type = [UInt32(7), 7, 7, 4, 9, 11, 0, 5, 99].randomElement(using: &numbers)!
            map.append(entry(type, page: .random(in: 0..<64, using: &numbers), .random(in: 0..<24, using: &numbers)))
        }
        for _ in 0..<Int.random(in: 0...3, using: &numbers) {
            excluded.append(MemoryExclusion(start: Address(.random(in: 0..<(80 * 4096), using: &numbers)),
                                            bytes: .random(in: 0..<40_000, using: &numbers),
                                            isRam: .random(using: &numbers)))
        }
        let low: UInt64 = .random(using: &numbers) ? 32 : 0
        // 1 usable, 2 reserved, 3 no RAM.
        var model = [Int](repeating: 3, count: 128)
        for page in 0..<UInt64(128) {
            var found = 0
            for part in map where part.start / 4096 <= page && page < part.start / 4096 + part.pages {
                found = max(found, [7, 4].contains(part.type) ? 1 : [9, 5].contains(part.type) ? 2 : 3)
            }
            guard found > 0 else { continue }
            for part in excluded where part.bytes > 0
                && part.start.rawValue < (page + 1) * 4096 && part.start.rawValue + part.bytes > page * 4096 {
                found = max(found, part.isRam ? 2 : 3)
            }
            model[Int(page)] = found == 1 && page < low ? 2 : found
        }
        var got = [Int](repeating: 3, count: 128)
        do throws(Errno) {
            let result = try clean(bytes(map), excluding: excluded, lowLimit: low * 4096)
            var end: UInt64 = 0
            var last: Bool?
            for part in result.runs {
                // Sorted, and alike neighbours are joined.
                #expect(part.start.rawValue >= end && (part.start.rawValue > end || part.isUsable != last))
                end = part.end
                last = part.isUsable
                for page in (part.start.rawValue / 4096)..<(part.end / 4096) { got[Int(page)] = part.isUsable ? 1 : 2 }
            }
            #expect(got == model)
        } catch {
            #expect(error == .ENOMEM && !model.contains(1))
        }
    }
}
