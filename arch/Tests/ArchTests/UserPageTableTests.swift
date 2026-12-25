// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Testing

/// What a program's entry is, by ISA. Every number here is written out from the manuals, and
/// none is computed by the code under test.
struct ISACase: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let layout: any PageTableLayout
    /// The entry of a page at 0x4000_0000, normal memory, for the protections of the bits
    /// 1 to 7: r, w, rw, x, rx, wx, rwx.
    let entries: [UInt64]
    /// The same page with no mapping but the number.
    let kept: UInt64
    /// The first address that no entry holds, less a page.
    let highest: UInt64
}

/// Intel SDM vol. 3, 4.5: P 0, R/W 1, U/S 2, PWT 3, PCD 4, A 5, D 6, G 8, XD 63.
private let amd64 = ISACase(
    testDescription: "amd64", layout: AMD64PageTable(hasGigabytePages: true),
    entries: [0x8000_0000_4000_0025, 0x8000_0000_4000_0067, 0x8000_0000_4000_0067,
              0x0000_0000_4000_0025, 0x0000_0000_4000_0025, 0x0000_0000_4000_0067,
              0x0000_0000_4000_0067],
    kept: 0x4000_0200, highest: 0x000f_ffff_ffff_f000)

/// Arm manual, D8.3: valid (0), page (1), AttrIndx (4:2), AP[1] user (6), AP[2] read-only (7),
/// SH (9:8) inner, AF (10), nG (11), PXN (53), UXN (54). 55 is software's.
private let arm64 = ISACase(
    testDescription: "arm64", layout: ARM64PageTable(physicalAddressBits: 48),
    entries: [0x0060_0000_4000_0fc7, 0x0060_0000_4000_0f47, 0x0060_0000_4000_0f47,
              0x0020_0000_4000_0fc7, 0x0020_0000_4000_0fc7, 0x0020_0000_4000_0f47,
              0x0020_0000_4000_0f47],
    kept: 0x0080_0000_4000_0000, highest: 0x0000_ffff_ffff_f000)

/// Privileged manual, "Sv39": V 0, R 1, W 2, X 3, U 4, G 5, A 6, D 7, RSW 9:8, PPN 53:10.
private let riscv64 = ISACase(
    testDescription: "riscv64", layout: RISCV64PageTable(hasSvpbmt: true),
    entries: [0x1000_0053, 0x1000_00d7, 0x1000_00d7, 0x1000_005b, 0x1000_005b, 0x1000_00df,
              0x1000_00df],
    kept: 0x1000_0200, highest: 0x00ff_ffff_ffff_f000)

private let cases = [amd64, arm64, riscv64]

private func protection(_ raw: UInt8) -> Protection { Protection(rawValue: raw)! }

/// What the CPU allows for what was asked: read always, write and execute as asked.
private let allowed: [UInt8] = [1, 3, 3, 5, 5, 7, 7]

@Suite struct UserPageTableTests {
    private let at = Address<Physical>(0x4000_0000)

    @Test(arguments: cases) func everyProtectionHasTheManualsBits(_ isa: ISACase) throws {
        for raw: UInt8 in 1...7 {
            let entry = try isa.layout.userLeaf(at, protection(raw), .normal)
            #expect(entry.bits == isa.entries[Int(raw) - 1], "protection \(raw)")
        }
    }

    @Test(arguments: cases) func noProtectionIsNoMapping(_ isa: ISACase) throws {
        let entry = try isa.layout.userLeaf(at, .none, .normal)
        #expect(entry == .none)
        #expect(isa.layout.decodeUser(entry) == .none)
    }

    @Test(arguments: cases) func decodeGivesBackWhatWasMade(_ isa: ISACase) throws {
        for address in [0, 0x4000_0000, isa.highest] {
            for raw: UInt8 in 1...7 {
                for type: MemoryType in [.normal, .writeCombining, .device] {
                    let entry = try isa.layout.userLeaf(Address(address), protection(raw), type)
                    let wanted = protection(allowed[Int(raw) - 1])
                    #expect(isa.layout.decodeUser(entry)
                        == .page(UserLeaf(Address(address), wanted, isDirty: wanted.contains(.write), type)))
                    // The kernel's walker takes it for a leaf, of a program's.
                    guard case .leaf(let physical, let access, let found) = isa.layout.decode(entry, level: 0) else {
                        Issue.record("no leaf: \(entry.bits)")
                        continue
                    }
                    #expect(physical.rawValue == address && access.isUser && !access.isGlobal && found == type)
                }
            }
        }
    }

    @Test(arguments: cases) func aKeptNumberIsNoMappingAndNotEmpty(_ isa: ISACase) {
        #expect(isa.layout.kept(at).bits == isa.kept)
        // No bit that any of the three takes for a mapping.
        #expect(isa.layout.kept(at).bits & 1 == 0)
        for address in [0, 0x4000_0000, isa.highest] {
            let entry = isa.layout.kept(Address(address))
            #expect(entry != .none && entry.bits & 1 == 0)
            #expect(isa.layout.decodeUser(entry) == .kept(Address(address)))
            // Not a table, at any level.
            for level in 0...isa.layout.topLevel {
                #expect(isa.layout.decode(entry, level: level) == .kept(Address(address)))
            }
        }
        #expect(isa.layout.decode(.none, level: 0) == .none)
        #expect(isa.layout.decodeUser(.none) == .none)
    }

    @Test(arguments: cases) func takingWriteAway(_ isa: ISACase) throws {
        for raw: UInt8 in 1...7 {
            let entry = isa.layout.withoutWrite(try isa.layout.userLeaf(at, protection(raw), .normal))
            // As the entry without write: that of r for r, w and rw, that of x or rx for the rest.
            let wanted = isa.entries[raw & 4 == 0 ? 0 : 4]
            #expect(entry.bits == wanted, "protection \(raw)")
            #expect(isa.layout.withoutWrite(entry) == entry)
        }
        let highest = isa.layout.withoutWrite(try isa.layout.userLeaf(Address(isa.highest), .all, .device))
        #expect(isa.layout.decodeUser(highest)
            == .page(UserLeaf(Address(isa.highest), protection(5), isDirty: false, .device)))
        #expect(isa.layout.withoutWrite(.none) == .none)
        #expect(isa.layout.withoutWrite(isa.layout.kept(at)) == isa.layout.kept(at))
    }

    @Test(arguments: cases) func addressesThatDoNotFit(_ isa: ISACase) {
        for address in [0x1001, isa.highest + 4096] {
            #expect(throws: Errno.EINVAL) { try isa.layout.userLeaf(Address(address), .read, .normal) }
        }
    }

    /// Memory types: PWT and PCD, AttrIndx, and Svpbmt's bits or our own.
    @Test func otherMemoryTypes() throws {
        func bits(_ layout: any PageTableLayout, _ type: MemoryType) throws -> UInt64 {
            try layout.userLeaf(Address(0x4000_0000), .read, type).bits
        }
        #expect(try bits(amd64.layout, .device) == 0x8000_0000_4000_003d)
        #expect(try bits(arm64.layout, .device) == 0x0060_0000_4000_0fc3)
        #expect(try bits(riscv64.layout, .device) == 0x4000_0000_1000_0053)
        #expect(try bits(riscv64.layout, .writeCombining) == 0x2000_0000_1000_0053)
        let plain = RISCV64PageTable(hasSvpbmt: false)
        #expect(try bits(plain, .device) == 0x1000_0153)
        #expect(throws: Errno.EOPNOTSUPP) { try bits(plain, .writeCombining) }
    }

    @Test func theKernelsSlotsOfARoot() {
        #expect(amd64.layout.kernelRootSlots == 256..<512)
        #expect(riscv64.layout.kernelRootSlots == 256..<512)
        #expect(arm64.layout.kernelRootSlots.isEmpty)
    }

    /// CTR_EL0: IminLine 3:0 and DminLine 19:16, in words, L1Ip 15:14, IDC 28, DIC 29.
    @Test func arm64CacheType() {
        // Cortex-A72's: 64-byte lines, PIPT.
        let plain = ARM64CacheType(0x8444_c004)
        #expect(plain.dataLine == 64 && plain.instructionLine == 64 && plain.isPhysicallyTagged)
        #expect(!plain.skipsDataClean && !plain.skipsInstructionInvalidate)
        let other = ARM64CacheType(0x3003_8005)
        #expect(other.dataLine == 32 && other.instructionLine == 128 && !other.isPhysicallyTagged)
        #expect(other.skipsDataClean && other.skipsInstructionInvalidate)
        #expect(!ARM64CacheType(1 << 28).skipsInstructionInvalidate)
    }
}
