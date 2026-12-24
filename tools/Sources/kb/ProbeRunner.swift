// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore
import Synchronization

struct ProbeRunner: Sendable {
    static let directory = "tests/probes"

    struct Outcome: Sendable {
        var probe: String
        var place: String
        var failure: String?
    }

    /// The compiler and flags of the kernel's build, as CMake wrote them.
    static func command(for isa: ISA) throws -> [String] {
        try String(contentsOfFile: "build/\(isa)/swift-command.txt", encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func run(isas: [ISA], only filter: String?) throws -> [Outcome] {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory)
            .filter { $0.hasSuffix(".swift") && (filter == nil || $0.contains(filter!)) }.sorted()
        if files.isEmpty { throw Failure(message: "no probe matches '\(filter ?? "")'") }

        var jobs: [@Sendable () throws -> Outcome] = []
        for file in files {
            let source = try String(contentsOfFile: "\(directory)/\(file)", encoding: .utf8)
            let probe: Probe
            do { probe = try Probe(parsing: source) } catch {
                throw Failure(message: "\(directory)/\(file):\(error.line): \(error.description)")
            }
            for isa in isas {
                let command = try command(for: isa)
                for level in Optimisation.allCases {
                    jobs.append { try outcome(of: probe, file: file, command: command, isa: isa, level: level) }
                }
            }
        }

        // Threads and not tasks: each job is one blocking wait for a compiler.
        let work = jobs
        let results = Mutex([Result<Outcome, any Error>?](repeating: nil, count: work.count))
        DispatchQueue.concurrentPerform(iterations: work.count) { index in
            let result = Result { try work[index]() }
            results.withLock { $0[index] = result }
        }
        return try results.withLock { $0 }.compactMap { try $0?.get() }
    }

    static func outcome(of probe: Probe, file: String, command: [String],
                        isa: ISA, level: Optimisation) throws -> Outcome {
        let output = "build/\(isa)/probes/\(level.rawValue.dropFirst())"
        try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
        let object = "\(output)/\(file.dropLast(6)).o"
        try? FileManager.default.removeItem(atPath: object)
        let compiled = try capture(command[0], Array(command.dropFirst()) + [
            "-wmo", level.rawValue, "-I", directory,
            // Some probes show what the compiler refuses to do with our own types.
            "-I", "build/\(isa)/modules/foundation-swift", "-I", "foundation/include", "-c", "\(directory)/\(file)", "-o", object,
        ])
        func report(_ failure: String?) -> Outcome {
            Outcome(probe: file, place: "\(isa) \(level.rawValue)", failure: failure)
        }

        let crashed = compiled.output.contains("Stack dump:")
        switch probe.expectation(isa, level) {
        case .crash:
            return report(crashed ? nil : "expected the compiler to crash, and it did not")
        case .error(let text):
            if crashed { return report("the compiler crashed:\n\(compiled.output)") }
            if compiled.succeeded { return report("expected an error, and it compiled") }
            return report(compiled.output.contains(text) ? nil : "another error than '\(text)':\n\(compiled.output)")
        case .compiles:
            guard compiled.succeeded else { return report("did not compile:\n\(compiled.output)") }
        }

        let checks = probe.checks(isa, level)
        if checks.isEmpty { return report(nil) }
        let tools = URL(fileURLWithPath: command[0]).deletingLastPathComponent().path
        let names = try capture("\(tools)/llvm-nm", ["--just-symbol-name", object])
        let code = try capture("\(tools)/llvm-objdump", ["-dr", "--no-show-raw-insn", object])
        guard names.succeeded, code.succeeded else { return report("cannot read \(object)") }
        let listing = ObjectListing(names: names.output, disassembly: code.output)
        let failures = checks.compactMap { listing.failure(of: $0) }
        return report(failures.isEmpty ? nil : failures.joined(separator: "\n"))
    }
}
