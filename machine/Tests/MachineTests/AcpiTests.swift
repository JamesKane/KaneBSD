// SPDX-License-Identifier: BSD-2-Clause
// One small set of tables for each rule of ACPI, and for each fault.
import Testing
@testable import KernelFoundation
@testable import Machine

private func amd64(_ tables: [[UInt8]], console: String? = nil) -> Firmware {
    Firmware(isa: .amd64, acpi: acpiPieces(tables), console: console)
}

private let plain = [localApic(0), ioApic(at: 0xfec0_0000, base: 0)]

@Suite struct AcpiTables {
    @Test func theSmallMachine() throws {
        try resolved(amd64([madt(plain)])) {
            let faults = $0.faultKinds()
            #expect(faults == [])
            let order = $0.order.count
            #expect(order == $0.graph.count)
            let console = $0.memory("console")
            #expect(console == [])
            let interrupts = $0.interrupts("console")
            #expect(interrupts == ["ioapic@fec00000 4"])
        }
    }

    @Test func linesGoToTheirIoApic() throws {
        let tables = [madt([localApic(0), ioApic(at: 0xfec0_0000, base: 0), ioApic(at: 0xfec1_0000, base: 24),
                            override(4, to: 30, flags: 0xf), override(9, to: 9, flags: 0xd)])]
        try resolved(amd64(tables)) {
            let interrupts = $0.interrupts("console")
            #expect(interrupts == ["ioapic@fec10000 30"])
            let line = $0.graph.legacyLines[9]
            #expect(line.number == 9 && line.trigger == .levelHigh)
        }
        // No I/O APIC has the line.
        try resolved(amd64([madt([localApic(0), ioApic(at: 0xfec0_0000, base: 16)])])) {
            let isWrong = $0.isFaulted(.danglingReference, on: "console")
            #expect(isWrong)
        }
    }

    @Test func processors() throws {
        // Both kinds of entry may name one processor; one that is not there yet is kept.
        let entries = plain + [x2apic(0), localApic(1, flags: 0), x2apic(1), localApic(2, flags: 2), x2apic(300),
                               localApic(3, flags: 0)]
        try resolved(amd64([madt(entries)])) {
            let cpus = $0.graph.cpus()
            var ids: [UInt64] = []
            var startable: [Bool] = []
            for index in 0..<cpus.count {
                guard case .cpu(let cpu) = $0.graph.block(cpus[index]).kind else { continue }
                ids.append(cpu.hardwareId)
                startable.append(cpu.canStart)
            }
            #expect(ids == [0, 1, 2, 300])
            #expect(startable == [true, true, false, true])
            let faults = $0.faultKinds()
            #expect(faults == [])
        }
        // Twice in entries of one type.
        try resolved(amd64([madt(plain + [localApic(1), localApic(1)])])) {
            let faults = $0.faultKinds()
            #expect(faults == [.duplicateCpu])
        }
    }

    @Test func whatIsMissing() throws {
        try resolved(Firmware(isa: .amd64, bootCpu: 9, acpi: acpiPieces([madt(plain)]))) {
            let faults = $0.faultKinds()
            #expect(faults == [.bootCpuMissing])
            let fatal = $0.faults.isFatal
            #expect(fatal)
        }
        try resolved(amd64([])) {
            let faults = $0.faultKinds()
            #expect(faults.contains(.noInterruptController) && faults.contains(.noTimer))
        }
    }

    @Test func gic() throws {
        let tables = [madt([
            gicd(at: 0x800_0000),
            gicc(uid: 0, mpidr: 0, maintenance: 25, redistributor: 0x80a_0000),
            gicc(uid: 1, mpidr: 0x8000_0001, maintenance: 25, redistributor: 0x80c_0000),
            gicc(uid: 2, mpidr: 0x100, flags: 1 << 3, maintenance: 25, redistributor: 0x900_0000),
        ])]
        try resolved(Firmware(isa: .arm64, acpi: acpiPieces(tables))) {
            let gic = $0.memory("gic@8000000")
            #expect(gic == [0x800_0000, 0x80a_0000, 0x900_0000])
            let ranges = $0.graph.ranges(of: $0.id("gic@8000000"))
            let joined = ranges[1].range
            #expect(joined == .memory(PhysicalRange(base: Address(0x80a_0000), size: 0x4_0000)))
            let own = $0.interrupts("gic@8000000")
            #expect(own == ["gic@8000000 25"])
            // No PSCI: only the CPU that runs.
            let cpu = $0.block("cpu@1").kind
            guard case .cpu(let description) = cpu else { Issue.record("no CPU"); return }
            #expect(!description.canStart)
            let faults = $0.faultKinds()
            #expect(faults == [.noTimer])
        }
        // GICv2 is a controller that we do not know.
        try resolved(Firmware(isa: .arm64, acpi: acpiPieces([madt([gicd(at: 0x800_0000, version: 2), gicc(uid: 0, mpidr: 0)])]))) {
            let kind = $0.block("gic@8000000").kind
            #expect(kind == .unknown)
        }
    }

    @Test func consoles() throws {
        let port = spcr(generic(space: 1, 0x2f8), interruptType: 1, irq: 3)
        try resolved(amd64([madt(plain), port])) {
            let console = $0.graph.console
            #expect(console == $0.id("uart@2f8"))
            let interrupts = $0.interrupts("uart@2f8")
            #expect(interrupts == ["ioapic@fec00000 3"])
        }
        // The loader's setting counts before SPCR, and names its block when the registers agree.
        try resolved(amd64([madt(plain), port], console: "io:0x2f8")) {
            let console = $0.graph.console
            #expect(console == $0.id("uart@2f8"))
        }
        try resolved(amd64([madt(plain), port], console: "io:0x3e8")) {
            let console = $0.graph.console
            #expect(console == $0.id("console"))
        }
        try resolved(amd64([madt(plain), port], console: "nonsense")) {
            let faults = $0.faultKinds()
            #expect(faults == [.badConsole])
            let console = $0.graph.console
            #expect(console == $0.id("uart@2f8"))
        }
        // An SPCR with no address says that there is none; a PC still has its first port.
        try resolved(amd64([madt(plain), spcr(generic(space: 0, 0))])) {
            let console = $0.graph.console
            #expect(console == $0.id("console"))
        }
    }

    @Test func tablesThatAreWrong() throws {
        var bad = madt(plain)
        bad[40] ^= 1
        try resolved(amd64([bad])) {
            let faults = $0.faultKinds()
            #expect(faults == [.badChecksum, .noInterruptController, .noTimer, .bootCpuMissing]
                    || faults.first == .badChecksum)
        }
        // An entry of no length, which would never end.
        try resolved(amd64([madt(plain + [[0, 0, 0, 0]])])) {
            let faults = $0.faultKinds()
            #expect(faults == [.badTable])
        }
        // A length past the end of the memory, and one above the limit.
        for length: UInt32 in [0x10_0001, 0x8000, 35] {
            var long = madt(plain)
            long.replaceSubrange(4..<8, with: little(UInt64(length), 4))
            try resolved(amd64([long])) {
                let first = $0.faultKinds().first
                #expect(first == .badTable, "\(length)")
            }
        }
        try resolved(amd64([madt(plain), hpet(at: 0)])) {
            let faults = $0.faultKinds()
            #expect(faults == [.badTable])
        }
        try resolved(amd64([madt(plain), hpet(at: .max - 8)])) {
            let faults = $0.faultKinds()
            #expect(faults == [.badRegister])
        }
        // Buses 3 down to 1.
        let mcfg = acpiTable("MCFG", little(0, 8) + little(0xe000_0000, 8) + little(0, 2) + [3, 1] + little(0, 4))
        try resolved(amd64([madt(plain), mcfg])) {
            let isWrong = $0.block("pcie@e0000000").isWrong
            #expect(isWrong)
        }
    }

    @Test func rootsThatAreRefused() throws {
        func refused(_ change: (inout [Memory.Piece]) -> Void, _ comment: Comment) {
            var pieces = acpiPieces([madt(plain)])
            change(&pieces)
            #expect(throws: Errno.ENXIO, comment) { _ = try report(Firmware(isa: .amd64, acpi: pieces)) }
        }
        refused({ $0[0].bytes[0] = 0 }, "signature")
        refused({ $0[0].bytes[9] ^= 1 }, "first checksum")
        refused({ $0[0].bytes[33] ^= 1 }, "second checksum")
        refused({ $0[0].bytes[15] = 0 }, "revision 0")
        refused({ $0[1].bytes[10] ^= 1 }, "XSDT's checksum")
        refused({ $0.removeSubrange(1...) }, "no XSDT")
        // Nothing at the address.
        #expect(throws: Errno.ENXIO) { _ = try report(Firmware(isa: .amd64, acpi: [])) }
        #expect(throws: Errno.ENXIO) { _ = try report(Firmware(isa: .amd64)) }
    }

    @Test func arm64TakesWhatThereIs() throws {
        let tables = acpiPieces([madt([gicd(at: 0x800_0000), gicc(uid: 0, mpidr: 0)])])
        let tree = try corpus("arm64-virt.dtb")
        func source(_ firmware: Firmware) throws -> (Bool, Bool) {
            try resolved(firmware) { ($0.isAcpi, $0.faults.contains(.badAcpi) || $0.faults.contains(.badDeviceTree)) }
        }
        var firmware = Firmware(isa: .arm64, deviceTree: tree, acpi: tables)
        #expect(try source(firmware) == (true, false))
        firmware.order = "fdt,acpi"
        #expect(try source(firmware) == (false, false))
        firmware.order = "acpi,fdt"
        #expect(try source(firmware) == (true, false))
        firmware.order = nil
        firmware.acpi![0].bytes[0] = 0
        #expect(try source(firmware) == (false, true))
        firmware = Firmware(isa: .arm64, deviceTree: [1, 2, 3], acpi: tables, order: "fdt")
        #expect(try source(firmware) == (true, true))
        // amd64 has no devicetree, and riscv64 no ACPI.
        #expect(throws: Errno.ENXIO) { _ = try report(Firmware(isa: .amd64, deviceTree: tree)) }
        #expect(throws: Errno.ENXIO) { _ = try report(Firmware(isa: .riscv64, acpi: tables)) }
    }
}
