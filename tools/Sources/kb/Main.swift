// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

let usage = """
    usage: ./kb <command> [amd64|arm64|riscv64 ...]

      build    configure and build the kernel, with its build checks
      boot     build, then boot the kernel in QEMU through FreeBSD's loader.efi
               (--memory <size>: with that much RAM, as in 256G)
      loader   build that loader from ../freebsd-src, when it is missing or old
      oracle   build stock FreeBSD, when it is missing or old, and run <script> on it
      compare  build, then run <script> on stock FreeBSD and on our kernel, and compare
      measure  trace what stock FreeBSD's programs ask of their kernel, from boot to
               installing a package, into docs/contract/ (uses the network)
      abi      import FreeBSD's headers and generate from them, into contract/abi/
               (--check: only compare)
      probe    check what the designs assume about the compiler (--only <text>: some probes)
      test     build, then test the tools, the model checker, the build checks, the probes,
               a boot and the ways a kernel panics (--long: fuzz the parsers for a minute)
      dump     <file>: read a crash dump of the kernel that is built
      clean    delete the build trees

    With no ISA named, a command covers all three. <script> is a file for /bin/sh, named
    before the ISAs. Without one it is tests/oracle/shell.sh.
    """

@main struct Main {
    static func main() {
        RunningMachines.endWithUs()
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
        if command == "dump" {
            guard arguments.count == 1 || arguments.count == 2 else { throw Failure(message: "dump needs a file\n\(usage)") }
            var isa: ISA?
            if arguments.count == 2 {
                guard let named = ISA(rawValue: arguments[1]) else { throw Failure(message: "'\(arguments[1])' is not an ISA") }
                isa = named
            }
            print(try readDump(arguments[0], isa: isa))
            return
        }
        var filter: String?
        if command == "probe", let index = arguments.firstIndex(of: "--only") {
            guard index + 1 < arguments.count else { throw Failure(message: "--only needs a text") }
            filter = arguments[index + 1]
            arguments.removeSubrange(index...index + 1)
        }
        var memory: String?
        if command == "boot", let index = arguments.firstIndex(of: "--memory") {
            guard index + 1 < arguments.count else { throw Failure(message: "--memory needs a size") }
            memory = arguments[index + 1]
            arguments.removeSubrange(index...index + 1)
        }
        var checkOnly = false
        if command == "abi", let index = arguments.firstIndex(of: "--check") {
            checkOnly = true
            arguments.remove(at: index)
        }
        if command == "abi", !arguments.isEmpty { throw Failure(message: "abi always covers every ISA") }
        if command == "test", let index = arguments.firstIndex(of: "--long") {
            setenv("KANE_FUZZ_SECONDS", "60", 1)
            arguments.remove(at: index)
        }
        var script = "tests/oracle/shell.sh"
        if command == "oracle" || command == "compare", let first = arguments.first, ISA(rawValue: first) == nil {
            script = arguments.removeFirst()
            guard FileManager.default.fileExists(atPath: script) else { throw Failure(message: "there is no script '\(script)'") }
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
            try boot(isas, memory: memory)
        case "loader":
            for isa in isas { try FreeBSD(isa).buildLoaderIfNeeded() }
        case "oracle":
            for isa in isas {
                let transcript = try Machine(isa: isa).run(script: script, kernel: nil, timeout: .seconds(600))
                print("== \(isa), stock, exit status \(transcript.status)\n\(transcript.lines.joined(separator: "\n"))")
            }
        case "compare":
            try build(isas)
            for isa in isas { try compare(isa, script) }
        case "measure":
            for isa in isas { try measure(isa) }
        case "abi":
            // Only the compiler's command is needed. CMake writes that first, and then fails
            // when a file that this command writes is missing.
            for isa in isas { do { try configure(isa) } catch { _ = try ProbeRunner.command(for: isa) } }
            try checkOnly ? ABI().check() : ABI().write()
        case "probe":
            for isa in isas {
                try configure(isa)
                try execute("cmake", ["--build", "--preset", isa.rawValue, "--target", "foundation-swift"])
            }
            try probe(isas, only: filter)
        case "test":
            try execute("swift", ["test", "--quiet", "--package-path", "tools", "--scratch-path", "build/tools"])
            try execute("swift", ["test", "--quiet", "--package-path", "foundation", "--scratch-path", "build/foundation"])
            try execute("swift", ["test", "--quiet", "--package-path", "machine", "--scratch-path", "build/machine"])
            try execute("swift", ["test", "--quiet", "--package-path", "lib/maps", "--scratch-path", "build/maps"])
            try execute("swift", ["test", "--quiet", "--package-path", "lib/archive", "--scratch-path", "build/archive"])
            try execute("swift", ["test", "--quiet", "--package-path", "lib/signals", "--scratch-path", "build/signals"])
            try execute("swift", ["test", "--quiet", "--package-path", "lib/elf", "--scratch-path", "build/elf"])
            try execute("swift", ["test", "--quiet", "--package-path", "services/fs-tmpfs", "--scratch-path", "build/fs-tmpfs"])
            try execute("swift", ["test", "--quiet", "--package-path", "services/terminal", "--scratch-path", "build/terminal"])
            try execute("swift", ["test", "--quiet", "--package-path", "arch", "--scratch-path", "build/arch"])
            try execute("swift", ["test", "--quiet", "--package-path", "check", "--scratch-path", "build/check"])
            try execute("swift", ["test", "--quiet", "--package-path", "core", "--scratch-path", "build/core"])
            try execute("swift", ["test", "--quiet", "--package-path", "services/security", "--scratch-path", "build/security"])
            try execute("swift", ["test", "--quiet", "--package-path", "services/process", "--scratch-path", "build/process"])
            try execute("swift", ["test", "--quiet", "--package-path", "services/vfs", "--scratch-path", "build/vfs"])
            try execute("swift", ["test", "--quiet", "--package-path", "contract", "--scratch-path", "build/contract"])
            try execute("swift", ["test", "--quiet", "--package-path", "check/Models", "--scratch-path", "build/models"])
            try build(isas)
            try ABI().check()
            for isa in isas { try execute("ctest", ["--preset", isa.rawValue]) }
            try probe(isas, only: nil)
            try boot(isas)
            try PanicTest.run(isas)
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
            if isa == isas[0] { try Checks.run(isa) }  // the source is the same for all
            try execute("cmake", ["--build", "--preset", isa.rawValue])
        }
    }

    static func boot(_ isas: [ISA], memory: String? = nil) throws {
        for isa in isas {
            try boot(Machine(isa: isa, memory: memory), "\(isa)")
            // One CPU in the middle of the list does not start, and the others run.
            try boot(
                Machine(isa: isa, memory: memory), "\(isa) with a CPU refused",
                settings: "debug.kane.test_refuse_cpu=\"2\"\n")
            // With threads preempted at random from the start to the end. The kernel prints
            // the seed too, and the same one again preempts at the same draws.
            let seed = UInt32.random(in: 1...UInt32.max)
            try boot(
                Machine(isa: isa, memory: memory), "\(isa) with random preemption, seed \(seed),",
                settings: "debug.kane.preempt_seed=\"\(seed)\"\n")
            if isa == .arm64 { try boot(Machine(isa: isa, name: "machine-el2", isAtEL2: true, memory: memory), "arm64 at EL2") }
        }
    }

    private static func boot(_ machine: Machine, _ name: String, settings: String = "") throws {
        var machine = machine
        machine.preloadsRoot = true
        let kernel = "build/\(machine.isa)/image/kernel"
        // Memory for a dump, so that a panic can be looked at.
        switch try machine.boot(
            kernel: kernel, settings: "debug.kane.dump_memory=\"64\"\n" + settings, from: "KaneBSD: hello", to: "KaneBSD: halted",
            timeout: .seconds(120)) {
        case .reached(let report):
            print("== \(name) booted\n\(report)")
            if report.contains("FAILED") { throw Failure(message: "\(name): a test in the kernel failed") }
        case .panicked(let report, let dump):
            let hint = dump.map { "\nits memory is in \($0): read it with ./kb dump \($0)" } ?? ""
            throw Failure(message: "\(name): the kernel panicked:\n\(symbolise(report, kernel: kernel, isa: machine.isa))\(hint)")
        }
    }

    static func compare(_ isa: ISA, _ script: String) throws {
        let machine = Machine(isa: isa)
        let stock = try machine.run(script: script, kernel: nil, timeout: .seconds(600))
        let ours = try machine.run(script: script, kernel: "build/\(isa)/image/kernel", timeout: .seconds(600))
        if let difference = ours.difference(from: stock) {
            throw Failure(message: "\(isa): \(script) differs at \(difference)")
        }
        print("== \(isa): \(script) gives the same \(stock.lines.count) lines on both kernels")
    }

    static func measure(_ isa: ISA) throws {
        let results = try Machine(isa: isa).measure(timeout: .seconds(1800))
        let measurement = Measurement(trace: try String(contentsOfFile: "\(results)/trace", encoding: .utf8))
        guard !measurement.kinds.isEmpty else { throw Failure(message: "\(isa): the trace is empty. See \(results)") }
        let lists = "docs/contract/\(isa)"
        try? FileManager.default.removeItem(atPath: lists)
        try FileManager.default.createDirectory(atPath: lists, withIntermediateDirectories: true)
        print("== \(isa)")
        for (kind, names) in measurement.kinds.sorted(by: { $0.key < $1.key }) {
            try measurement.list(kind).write(toFile: "\(lists)/\(kind).txt", atomically: true, encoding: .utf8)
            print("\(kind): \(names.count)")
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
