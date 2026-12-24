// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

let usage = """
    usage: ./kb <command> [amd64|arm64|riscv64 ...]

      build    configure and build the kernel, with its build checks
      boot     build, then boot the kernel in QEMU through FreeBSD's loader.efi
      loader   build that loader from ../freebsd-src, when it is missing or old
      probe    check what the designs assume about the compiler (--only <text>: some probes)
      test     build, then test the tools, the build checks, the probes and a boot
      clean    delete the build trees

    With no ISA named, a command covers all three.
    """

@main struct Main {
    static func main() {
        do {
            try run()
        } catch let failure as Failure {
            FileHandle.standardError.write(Data("kb: \(failure.message)\n".utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("kb: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        guard !arguments.isEmpty else { throw Failure(message: "no command\n\(usage)") }
        let command = arguments.removeFirst()
        var filter: String?
        if command == "probe", let index = arguments.firstIndex(of: "--only") {
            guard index + 1 < arguments.count else { throw Failure(message: "--only needs a text") }
            filter = arguments[index + 1]
            arguments.removeSubrange(index...index + 1)
        }
        var isas = try arguments.map { name in
            guard let isa = ISA(rawValue: name) else { throw Failure(message: "'\(name)' is not an ISA\n\(usage)") }
            return isa
        }
        if isas.isEmpty { isas = ISA.allCases }

        switch command {
        case "build":
            try build(isas)
        case "boot":
            try build(isas)
            try boot(isas)
        case "loader":
            for isa in isas { try FreeBSD(isa).buildLoaderIfNeeded() }
        case "probe":
            for isa in isas { try configure(isa) }
            try probe(isas, only: filter)
        case "test":
            try execute("swift", ["test", "--quiet", "--package-path", "tools", "--scratch-path", "build/tools"])
            try build(isas)
            for isa in isas { try execute("ctest", ["--preset", isa.rawValue]) }
            try probe(isas, only: nil)
            try boot(isas)
        case "clean":
            for isa in isas { try? FileManager.default.removeItem(atPath: "build/\(isa)") }
        case "help", "--help", "-h":
            print(usage)
        default:
            throw Failure(message: "'\(command)' is not a command\n\(usage)")
        }
    }

    static func configure(_ isa: ISA) throws {
        try execute("cmake", ["--preset", isa.rawValue, "--log-level=WARNING"])
    }

    static func build(_ isas: [ISA]) throws {
        for isa in isas {
            print("== \(isa)")
            try configure(isa)
            try execute("cmake", ["--build", "--preset", isa.rawValue])
        }
    }

    static func boot(_ isas: [ISA]) throws {
        for isa in isas {
            let report = try Machine(isa: isa).boot(
                kernel: "build/\(isa)/image/kernel", from: "KaneBSD: hello", to: "KaneBSD: halted",
                timeout: .seconds(120))
            print("== \(isa) booted\n\(report)")
        }
    }

    static func probe(_ isas: [ISA], only filter: String?) throws {
        let outcomes = try ProbeRunner.run(isas: isas, only: filter)
        let failed = outcomes.filter { $0.failure != nil }
        for outcome in failed { print("FAILED \(outcome.probe) (\(outcome.place)): \(outcome.failure!)\n") }
        print("probes: \(outcomes.count - failed.count) of \(outcomes.count) as expected")
        if !failed.isEmpty { throw Failure(message: "the compiler does not do what the designs assume") }
    }
}
