// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Testing

@Suite struct AMD64PageTableTests {
    static let protections: [Access.Protection] = [.read, .readWrite, .readExecute]
    static let types: [MemoryType] = [.normal, .writeCombining, .device]

    @Test(arguments: [false, true]) func decodeGivesBackWhatLeafWasGiven(_ hasGigabytePages: Bool) throws {
        let layout = AMD64PageTable(hasGigabytePages: hasGigabytePages)
        for level in 0...layout.topLevel where layout.isLeafAllowed(at: level) {
            // A low and the highest address that an entry holds.
            for address in [layout.span(at: level), (1 << 52) - layout.span(at: level)] {
                for protection in Self.protections {
                    for type in Self.types {
                        for isUser in [false, true] {
                            for isGlobal in [false, true] {
                                let access = Access(protection, isUser: isUser, isGlobal: isGlobal)
                                let entry = try layout.leaf(Address(address), level: level, access, type)
                                #expect(layout.decode(entry, level: level) == .leaf(Address(address), access, type))
                            }
                        }
                    }
                }
            }
        }
    }

    /// Intel SDM vol. 3, 4.5: P 0, R/W 1, U/S 2, PWT 3, PCD 4, A 5, D 6, PS 7, G 8, XD 63.
    @Test func bitsAreTheManuals() throws {
        let layout = AMD64PageTable(hasGigabytePages: true)
        func bits(_ level: Int, _ access: Access, _ type: MemoryType) throws -> UInt64 {
            try layout.leaf(Address(0x4000_0000), level: level, access, type).bits
        }
        #expect(try bits(0, Access(.read), .normal) == 0x8000_0000_4000_0121)
        #expect(try bits(0, Access(.readWrite), .normal) == 0x8000_0000_4000_0163)
        #expect(try bits(0, Access(.readExecute), .normal) == 0x0000_0000_4000_0121)
        #expect(try bits(1, Access(.readWrite, isGlobal: false), .writeCombining) == 0x8000_0000_4000_00eb)
        #expect(try bits(2, Access(.readWrite), .device) == 0x8000_0000_4000_01fb)
        #expect(try bits(0, Access(.readExecute, isUser: true, isGlobal: false), .normal) == 0x4000_0005)
        #expect(layout.table(Address(0x1234_5000)).bits == 0x1234_5027)
    }

    @Test func foreignEntries() {
        let layout = AMD64PageTable(hasGigabytePages: true)
        #expect(layout.decode(.none, level: 0) == .none)
        // PAT, in a large leaf, is bit 12 and no part of the address. UC- is uncached too.
        #expect(layout.decode(PageTableEntry(bits: 0x8000_0000_0020_1093), level: 1)
            == .leaf(Address(0x20_0000), Access(.readWrite, isGlobal: false), .device))
        // Bit 7 of a level 0 entry is PAT, not a size. Bit 7 of the root is reserved.
        #expect(layout.decode(PageTableEntry(bits: 0x5081), level: 0)
            == .leaf(Address(0x5000), Access(.readExecute, isGlobal: false), .normal))
        #expect(layout.decode(PageTableEntry(bits: 0x5081), level: 3) == .table(Address(0x5000)))
    }

    @Test func refusals() {
        let small = AMD64PageTable(hasGigabytePages: false), large = AMD64PageTable(hasGigabytePages: true)
        func refuses(_ layout: AMD64PageTable, _ address: UInt64, _ level: Int) {
            #expect(throws: Errno.EINVAL) { try layout.leaf(Address(address), level: level, Access(.read), .normal) }
        }
        refuses(large, 0x1001, 0)
        refuses(large, 0x1000, 1)
        refuses(large, 0x20_0000, 2)
        refuses(large, 1 << 52, 0)
        refuses(large, 0, 3)
        refuses(large, 0, -1)
        refuses(small, 0, 2)
    }
}
