// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Testing

@Suite struct ARM64PageTableTests {
    static let widths = [40, 48]
    static let accesses = [Access.Protection.read, .readWrite, .readExecute].flatMap { protection in
        [false, true].flatMap { isUser in [false, true].map { Access(protection, isUser: isUser, isGlobal: $0) } }
    }
    static let types: [MemoryType] = [.normal, .writeCombining, .device]

    @Test(arguments: widths) func whatGoesInComesOut(_ width: Int) throws {
        let layout = ARM64PageTable(physicalAddressBits: width)
        for level in 0...2 {
            let highest = (1 << UInt64(width)) - layout.span(at: level)
            for address in [0, layout.span(at: level), highest] {
                for access in Self.accesses {
                    for type in Self.types {
                        let entry = try layout.leaf(Address(address), level: level, access, type)
                        #expect(layout.decode(entry, level: level) == .leaf(Address(address), access, type))
                    }
                }
            }
        }
        #expect(layout.decode(layout.table(Address(0x1234_5000)), level: 3) == .table(Address(0x1234_5000)))
        for level in 0...3 { #expect(layout.decode(.none, level: level) == .none) }
    }

    /// Descriptors written out from the Arm manual, D8.3: valid (0), page (1), AttrIndx (4:2),
    /// AP (7:6), SH (9:8), AF (10), nG (11), PXN (53), UXN (54).
    @Test func theManualsBits() throws {
        let layout = ARM64PageTable(physicalAddressBits: 48)
        func bits(_ level: Int, _ access: Access, _ type: MemoryType) throws -> UInt64 {
            try layout.leaf(Address(0x4000_0000), level: level, access, type).bits
        }
        // Kernel data: page, normal, inner shareable, AF, never executed.
        #expect(try bits(0, Access(.readWrite), .normal) == 0x0060_0000_4000_0707)
        // Kernel code: read-only, and only UXN.
        #expect(try bits(0, Access(.readExecute), .normal) == 0x0040_0000_4000_0787)
        #expect(try bits(0, Access(.read), .normal) == 0x0060_0000_4000_0787)
        // A program's code: AP[1], nG, and only PXN.
        #expect(try bits(0, Access(.readExecute, isUser: true, isGlobal: false), .normal) == 0x0020_0000_4000_0fc7)
        // A block of device memory, AttrIndx 0, and of non-cached, AttrIndx 2.
        #expect(try bits(1, Access(.readWrite), .device) == 0x0060_0000_4000_0701)
        #expect(try bits(2, Access(.readWrite), .writeCombining) == 0x0060_0000_4000_0709)
        #expect(layout.table(Address(0x4000_0000)).bits == 0x4000_0003)
        #expect(layout.topLevel == 3)
    }

    @Test(arguments: widths) func refusals(_ width: Int) {
        let layout = ARM64PageTable(physicalAddressBits: width)
        func refused(_ address: UInt64, _ level: Int) -> Bool {
            do throws(Errno) {
                _ = try layout.leaf(Address(address), level: level, Access(.read), .normal)
                return false
            } catch {
                return error == .EINVAL
            }
        }
        for level in 0...2 {
            #expect(refused(layout.span(at: level) / 2, level))
            #expect(refused(1 << UInt64(width), level))
        }
        #expect(refused(0, 3) && refused(0, -1))
        #expect(!layout.isLeafAllowed(at: 3) && layout.isLeafAllowed(at: 2))
    }

    /// More than 48 bits would need descriptors of another form.
    @Test func noMoreThan48Bits() {
        let layout = ARM64PageTable(physicalAddressBits: 52)
        #expect(throws: Errno.self) { try layout.leaf(Address(1 << 48), level: 0, Access(.read), .normal) }
    }

    /// Reserved forms: a block in the last table, and one above level 2.
    @Test func otherForms() {
        let layout = ARM64PageTable(physicalAddressBits: 48)
        #expect(layout.decode(PageTableEntry(bits: 0x4000_0001), level: 0) == .none)
        #expect(layout.decode(PageTableEntry(bits: 0x4000_0001), level: 3) == .none)
    }
}
