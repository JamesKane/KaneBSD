// SPDX-License-Identifier: BSD-2-Clause
// The executables of stock FreeBSD, from the world that `./kb oracle` builds. Without it
// these tests are skipped. `KANE_STOCK_ROOT` names another oracle directory than the
// repository's own build/freebsd/oracle.
import Foundation
import Testing
@testable import Elf

private let oracle: String = ProcessInfo.processInfo.environment["KANE_STOCK_ROOT"]
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../build/freebsd/oracle")
        .standardized.path

private let worlds: [(String, ElfMachine)] = [("amd64", .amd64), ("arm64", .arm64), ("riscv64", .riscv64)]
    .filter { FileManager.default.fileExists(atPath: "\(oracle)/\($0.0)/root/rescue") }

@Test(.enabled(if: !worlds.isEmpty, "no stock world under build/freebsd/oracle: run ./kb oracle"))
func theStockWorld() throws {
    let manager = FileManager.default
    for (isa, machine) in worlds {
        let root = "\(oracle)/\(isa)/root"
        var programs = 0, shared = 0, objects = 0, scripts = 0, dynamic = 0, unbranded = 0
        var seen = Set<UInt64>()
        for directory in ["rescue", "bin", "sbin", "lib", "libexec", "usr/bin", "usr/sbin", "usr/lib", "usr/libexec"] {
            guard let files = manager.enumerator(atPath: "\(root)/\(directory)") else { continue }
            while let name = files.nextObject() as? String {
                // Symbols split from their programs: without program headers, and nobody runs them.
                if "\(directory)/\(name)".hasPrefix("usr/lib/debug/") { continue }
                let path = "\(root)/\(directory)/\(name)"
                let attributes = try manager.attributesOfItem(atPath: path)
                guard attributes[.type] as? FileAttributeType == .typeRegular,
                      // One of each file that has several names, such as `/rescue`'s.
                      seen.insert((attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0).inserted,
                      let handle = FileHandle(forReadingAtPath: path) else { continue }
                let start = try handle.read(upToCount: 4) ?? Data()
                let isElf = start.elementsEqual([0x7f, 0x45, 0x4c, 0x46])
                let isScript = start.prefix(2).elementsEqual("#!".utf8)
                if !isElf && !isScript { continue }
                try handle.seek(toOffset: 0)
                let file = [UInt8](try handle.readToEnd() ?? Data())
                if isScript {
                    scripts += 1
                    let page = Array(file.prefix(4096))
                    var found = false
                    do throws(ShellLineError) {
                        found = try ShellLine.read(page: page.span.bytes, fileSize: UInt64(file.count),
                                                   isInterpreter: false) != nil
                    } catch {
                        Issue.record("\(path): \(error)")
                    }
                    #expect(found, "\(path)")
                    continue
                }
                let type = Int(file[16]) | Int(file[17]) << 8
                if type == 1 {
                    // An object for the linker, which nobody runs.
                    objects += 1
                    #expect(run(file, machine) == refusal(.type), "\(path)")
                    continue
                }
                let outcome = run(file, machine)
                #expect(outcome == modelled(file, machine), "\(path)")
                // A library that says no system, by header or note, is nobody's program: riscv64's
                // `libsys` is one. Stock refuses to run it, too.
                if name.contains(".so") && file[7] == 0 && outcome == refusal(.unknownBrand) {
                    unbranded += 1
                    continue
                }
                guard case .loaded(let program) = outcome else {
                    Issue.record("\(path): \(outcome)")
                    continue
                }
                #expect(program.abi == .freebsd && program.textSize > 0 && !program.mappings.isEmpty, "\(path)")
                #expect(program.start <= program.entry || !path.hasSuffix("sh"), "\(path)")
                if let interpreter = program.interpreter {
                    dynamic += 1
                    #expect(String(decoding: interpreter, as: UTF8.self) == "/libexec/ld-elf.so.1", "\(path)")
                    #expect(program.release >= 1_400_000, "\(path): release \(program.release)")
                }
                if directory == "lib" || name.contains(".so") { shared += 1 } else { programs += 1 }
                if name == "ld-elf.so.1" {
                    let interpreted = run(file, machine, role: .interpreter, base: 0x40_0000)
                    #expect(interpreted == modelled(file, machine, role: .interpreter, base: 0x40_0000))
                    if case .loaded(let linker) = interpreted {
                        #expect(linker.isRelocatable && linker.firstPage == 0x40_0000)
                    } else {
                        Issue.record("\(path) as an interpreter: \(interpreted)")
                    }
                }
            }
        }
        let summary = "elf stock \(isa): \(programs) programs (\(dynamic) with an interpreter), \(shared) libraries, "
            + "\(objects) objects, \(unbranded) without a brand, \(scripts) scripts\n"
        FileHandle.standardError.write(Data(summary.utf8))
        #expect(programs > 100 && shared > 50 && dynamic > 100)
    }
}
