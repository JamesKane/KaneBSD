// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import KernelFoundation
import Testing

// The page-table layouts are tested here too. The foundation calls up for these.
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) { memory.deallocate() }
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}

@Suite struct AddressMapTests {
    static let maps: [(String, AddressMap)] = [("amd64", .amd64), ("arm64", .arm64), ("riscv64", .riscv64)]

    @Test(arguments: maps.indices) func regionsDoNotTouch(_ index: Int) {
        let map = Self.maps[index].1
        let regions = [map.direct, map.frameRecords, map.dynamic, map.image].sorted { $0.start < $1.start }
        for (lower, upper) in zip(regions, regions.dropFirst()) { #expect(lower.last + 1 < upper.start) }
    }

    /// So that a region's root entries are its own.
    @Test(arguments: maps.indices) func regionsBeginAtARootEntry(_ index: Int) {
        let map = Self.maps[index].1
        for region in [map.direct, map.frameRecords, map.dynamic] {
            #expect(region.start % map.rootEntrySpan == 0 && region.size % map.rootEntrySpan == 0)
        }
    }

    /// 64 bytes for a frame at most.
    @Test(arguments: maps.indices) func recordsCoverTheDirectMap(_ index: Int) {
        let map = Self.maps[index].1
        #expect(map.direct.size / 4096 * 64 <= map.frameRecords.size)
    }

    @Test func bit14TellsAStackFromItsGuard() {
        let slot = AddressMap.amd64.dynamic.start + StackSlot.size
        for offset in stride(from: 0, to: StackSlot.size, by: 8) {
            #expect(((slot + offset) & (1 << 14) != 0) == (offset >= StackSlot.size - StackSlot.stackSize))
        }
    }
}

@Suite struct CpuSetTests {
    @Test func insertsRemovesAndVisits() {
        var set = CpuSet()
        for cpu: UInt32 in [0, 63, 64, 255] { set.insert(cpu) }
        set.remove(63)
        var seen: [UInt32] = []
        set.forEach { seen.append($0) }
        #expect(seen == [0, 64, 255] && set.count == 3 && !set.contains(63) && set.contains(64))
    }
}
