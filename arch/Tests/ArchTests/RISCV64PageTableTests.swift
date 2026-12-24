// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Testing

@Suite struct RISCV64PageTableTests {
    static let protections: [Access.Protection] = [.read, .readWrite, .readExecute]
    static let types: [MemoryType] = [.normal, .writeCombining, .device]

    @Test(arguments: [false, true]) func decodeGivesBackWhatLeafWasGiven(_ hasSvpbmt: Bool) throws {
        let layout = RISCV64PageTable(hasSvpbmt: hasSvpbmt)
        for level in 0...2 {
            #expect(layout.isLeafAllowed(at: level))
            for protection in Self.protections {
                for type in Self.types where hasSvpbmt || type != .writeCombining {
                    for isUser in [false, true] {
                        for isGlobal in [false, true] {
                            let access = Access(protection, isUser: isUser, isGlobal: isGlobal)
                            // The lowest and the highest address of the level.
                            for address in [0, layout.span(at: level), (1 << 56) - layout.span(at: level)] {
                                let at = Address<Physical>(address)
                                let entry = try layout.leaf(at, level: level, access, type)
                                #expect(layout.decode(entry, level: level) == .leaf(at, access, type))
                            }
                        }
                    }
                }
            }
        }
    }

    /// Written out from the manual: V 0, R 1, W 2, X 3, U 4, G 5, A 6, D 7, the page number
    /// from 10, Svpbmt's type at 62:61.
    @Test func entriesHaveTheManualsBits() throws {
        let with = RISCV64PageTable(hasSvpbmt: true), without = RISCV64PageTable(hasSvpbmt: false)
        #expect(try with.leaf(Address(0x8020_0000), level: 1, Access(.readWrite), .normal).bits == 0x2008_00e7)
        #expect(try with.leaf(Address(0x1000), level: 0, Access(.readExecute, isUser: true, isGlobal: false), .normal).bits == 0x4db)
        #expect(try with.leaf(Address(0x4000_0000), level: 2, Access(.read), .writeCombining).bits == 0x2000_0000_1000_00e3)
        #expect(try with.leaf(Address(0x1000_0000), level: 0, Access(.readWrite), .device).bits == 0x4000_0000_0400_00e7)
        // Without Svpbmt nothing that hardware reads says what a device's page is.
        #expect(try without.leaf(Address(0x1000_0000), level: 0, Access(.readWrite), .device).bits == 0x0400_01e7)
        #expect(with.table(Address(0x8030_1000)).bits == 0x200c_0401)
    }

    @Test func decodesTablesAndNothing() {
        let layout = RISCV64PageTable(hasSvpbmt: true)
        let at = Address<Physical>(0x8030_1000)
        #expect(layout.topLevel == 2)
        #expect(layout.decode(.none, level: 0) == .none)
        #expect(layout.decode(layout.table(at), level: 2) == .table(at))
        #expect(layout.decode(layout.table(at), level: 1) == .table(at))
        // There is no table below level 0: the manual has it fault.
        #expect(layout.decode(layout.table(at), level: 0) == .none)
    }

    @Test func refusesWhatAnEntryCannotHold() {
        let layout = RISCV64PageTable(hasSvpbmt: true)
        func error(_ address: UInt64, _ level: Int, _ type: MemoryType = .normal,
                   _ layout: RISCV64PageTable = RISCV64PageTable(hasSvpbmt: true)) -> Errno? {
            do throws(Errno) {
                _ = try layout.leaf(Address(address), level: level, Access(.read), type)
                return nil
            } catch {
                return error
            }
        }
        #expect(error(0x800, 0) == .EINVAL)
        #expect(error(0x1000, 1) == .EINVAL)
        #expect(error(0x20_0000, 2) == .EINVAL)
        #expect(error(1 << 56, 0) == .EINVAL)
        #expect(error(0, 3) == .EINVAL)
        #expect(error(0, -1) == .EINVAL)
        #expect(!layout.isLeafAllowed(at: 3) && !layout.isLeafAllowed(at: -1))
        #expect(error(0, 0, .writeCombining, RISCV64PageTable(hasSvpbmt: false)) == .EOPNOTSUPP)
    }

    @Test func hartMasksNameEachHartOnce() {
        let harts: [UInt64] = [3, 200, 66, 130, 67]
        var cpus = CpuSet()
        for cpu in harts.indices { cpus.insert(UInt32(cpu)) }
        var found: [[UInt64]] = []
        forEachHartMask(cpus, hart: { harts[Int($0)] }) { mask, base in found.append([base, mask]) }
        #expect(found == [[3, 1 | 1 << 63], [67, 1 | 1 << 63], [200, 1]])
        var none = 0
        forEachHartMask(CpuSet(), hart: { _ in 0 }) { _, _ in none += 1 }
        #expect(none == 0)
    }
}
