// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import Testing
@testable import KernelFoundation
@testable import Machine

struct Sample: CustomTestStringConvertible {
    var name: String
    var firmware: () throws -> Firmware
    var testDescription: String { name }
}

private func acpi(_ file: String) throws -> [Memory.Piece] { Memory.records(try corpus(file)) }

let samples: [Sample] = [
    Sample(name: "amd64-q35-acpi") { Firmware(isa: .amd64, acpi: try acpi("amd64-q35.acpi")) },
    Sample(name: "arm64-virt-acpi") { Firmware(isa: .arm64, acpi: try acpi("arm64-virt.acpi")) },
    Sample(name: "arm64-virt-el2-acpi") { Firmware(isa: .arm64, acpi: try acpi("arm64-virt-el2.acpi")) },
    Sample(name: "arm64-virt-dt") { Firmware(isa: .arm64, deviceTree: try corpus("arm64-virt.dtb")) },
    Sample(name: "arm64-virt-el2-dt") { Firmware(isa: .arm64, deviceTree: try corpus("arm64-virt-el2.dtb")) },
    Sample(name: "riscv64-virt-dt") { Firmware(isa: .riscv64, deviceTree: try corpus("riscv64-virt.dtb")) },
    Sample(name: "board-armada-3720-espressobin") {
        Firmware(isa: .arm64, deviceTree: try corpus("board-armada-3720-espressobin.dtb"))
    },
    // A 32-bit board: no ISA of ours, and read as arm64 reads it.
    Sample(name: "board-armada-388-gp") { Firmware(isa: .arm64, deviceTree: try corpus("board-armada-388-gp.dtb")) },
]

@Suite struct Corpus {
    @Test(arguments: samples) func readsAsExpected(_ sample: Sample) throws {
        let lines = try report(try sample.firmware()).joined(separator: "\n") + "\n"
        let path = "\(repository)/tests/corpus/\(sample.name).graph"
        if ProcessInfo.processInfo.environment["KANE_EXPECT"] == "write" {
            try lines.write(toFile: path, atomically: true, encoding: .utf8)
        }
        let expected = try String(contentsOfFile: path, encoding: .utf8)
        #expect(lines == expected)
    }

    /// What M1 needs, said in code and not only in the expected text.
    @Test(arguments: samples.prefix(6)) func qemuHasWhatM1Needs(_ sample: Sample) throws {
        try resolved(try sample.firmware()) { machine in
            let faults = machine.faults.count
            #expect(faults == 0)
            let cpus = machine.graph.cpus().count
            #expect(cpus == 4)
            let hasConsole = machine.graph.console != nil
            #expect(hasConsole)
        }
    }
}
