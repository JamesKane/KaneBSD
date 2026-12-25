// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore
import Synchronization

/// The ways a kernel ends on purpose (image/PanicTest.swift), and what each must say.
struct PanicTest {
    /// The value of `kane.test`.
    var name: String
    /// Text that the symbolised report holds.
    var expected: [String]
    /// When not empty, a dump is written, fetched and read, and the backtrace of CPU 0 in
    /// its report names these.
    var dumped: [String] = []

    static let all = [
        PanicTest(name: "panic", expected: [
            "panic: test: a panic on purpose, number 42\n", "  at Kernel/PanicTest.swift:", "panicOnPurpose",
            "kernel_main", PanicReport.end,
        ], dumped: ["panicOnPurpose", "kernel_main"]),
        PanicTest(name: "stack", expected: [
            "panic: stack check failed\n", "__stack_chk_fail", "overrunStack", "kernel_main", PanicReport.end,
        ]),
        PanicTest(name: "locked", expected: [
            "panic: test: a panic with the console lock held\n", "panicForTest", "kernel_main", PanicReport.end,
        ]),
        PanicTest(name: "rank", expected: [
            "panic: lock order: a lock of rank 24 is taken while one of rank 26 is held\n", "breakRanks", PanicReport.end,
        ]),
        PanicTest(name: "order", expected: [
            "panic: lock order: a thread waits for a vnode while it holds an address space's map\n", "breakOrder", PanicReport.end,
        ]),
        PanicTest(name: "nested", expected: [PanicReport.nested]),
        PanicTest(name: "trap", expected: ["or a check of the compiler's\n", "breakSwiftRule", "kernel_main", PanicReport.end]),
        // Its dump is written on the emergency stack.
        PanicTest(name: "overflow", expected: ["panic: stack overflow in thread overflower\n", "overflowStack", PanicReport.end],
                  dumped: ["overflowStack"]),
    ]

    /// A dump as `./kb dump` reads it: the panic, a backtrace of the CPU that panicked which
    /// names the function, and the message buffer.
    private static func check(dump: String?, of test: PanicTest, isa: ISA) -> [String] {
        guard let dump else { return ["\(isa): the panic left no dump"] }
        let text: String
        do { text = try readDump(dump, isa: isa) } catch { return ["\(isa): \((error as? Failure)?.message ?? "\(error)")"] }
        let cpus = text.components(separatedBy: "\n== ")
        func part(_ start: String) -> String { cpus.first { $0.hasPrefix(start) } ?? "" }
        var missing: [String] = []
        if !part("panic, on CPU 0").contains(test.expected[0]) { missing.append("the panic") }
        for name in test.dumped where !part("CPU 0,").contains(name) { missing.append("\(name) in CPU 0's backtrace") }
        // Each other CPU is stopped where it spins, and its thread is known.
        for cpu in 1...3 {
            if !(part("CPU \(cpu),").contains(": stopped") && part("CPU \(cpu),").contains("spinForPanic")) {
                missing.append("CPU \(cpu), stopped, with spinForPanic")
            }
            if !cpus.contains(where: { $0.contains(" spinner \(cpu),") && $0.contains("on CPU \(cpu)") }) {
                missing.append("the thread that CPU \(cpu) ran")
            }
        }
        // A thread that sleeps: its saved registers lead to where it left the CPU.
        let reaper = cpus.first { $0.hasPrefix("thread ") && $0.contains(" reaper,") } ?? ""
        if !reaper.contains("reap") || !reaper.contains("reschedule") { missing.append("the reaper's backtrace") }
        if !part("messages").contains("KaneBSD: hello from Swift") { missing.append("the messages") }
        if text.contains("damaged:") || text.contains("cut short") || text.contains("did not stop") {
            missing.append("a whole dump")
        }
        return missing.isEmpty ? [] : ["\(isa): the '\(test.name)' dump's report lacks \(missing):\n\(text.prefix(6000))"]
    }

    /// A panic that ends in the debugger: its commands answer, and `c` is refused.
    private static func debugAfterPanic(_ machine: Machine) -> [String] {
        let isa = machine.isa
        let kernel = "build/\(isa)/image/kernel"
        guard let image = FileManager.default.contents(atPath: kernel),
              let constants = elfSection(".rodata", in: Array(image)) else { return ["\(isa): \(kernel) has no .rodata"] }
        let mapped = "0x" + String((constants.address + 7) & ~7, radix: 16)
        let commands = ["help", "cpus", "bt", "bt 1", "bt 2", "bt 3", "regs", "regs 3", "x \(mapped) 2", "x 0x1000", "bt 99", "nonsense", "threads", "zones",
                        "frames", "dmesg", "c"]
        let steps = (commands + ["halt"]).map { (after: "db> ", send: $0 + "\r") }
        let text: String
        do {
            text = try machine.converse(kernel: kernel, settings: "kane.test=\"panic\"\ndebug.kane.debugger=\"1\"\n",
                                        steps: steps, ending: "halted\n", timeout: .seconds(120))
        } catch {
            return ["\(isa): the debugger after a panic: \((error as? Failure)?.message ?? "\(error)")"]
        }
        guard let start = text.range(of: "debugger on CPU 0") else { return ["\(isa): no debugger after the panic:\n\(text)"] }
        let session = String(text[start.lowerBound...])
        // The addresses of `bt`, to name them.
        let calls = session.split(separator: "\n").compactMap { line in
            line.hasPrefix("    0x") ? UInt64(line.dropFirst(6), radix: 16).map { $0 &- 1 } : nil
        }
        let names = symbolPlaces(calls, kernel: kernel, isa: isa).joined().joined(separator: "\n")
        var missing: [String] = []
        var expected = ["CPU 0: the debugger's", "\(mapped): 0x", "0x1000: not mapped as RAM", "that CPU has not stopped",
                        "no such command", " swapper state 1 on CPU 0", "frames, read without locks",
                        "zones, read without locks", "KaneBSD: hello from Swift", "refused: the kernel has panicked"]
        for cpu in 1...3 { expected += ["CPU \(cpu): stopped at 0x", " spinner \(cpu) state 1 on CPU \(cpu)"] }
        expected.append(isa == .amd64 ? "  rip 0x" : isa == .arm64 ? "  elr 0x" : "  sepc 0x")
        missing += expected.filter { !session.contains($0) }
        if !names.contains("panicOnPurpose") { missing.append("panicOnPurpose in bt") }
        let spinning = names.components(separatedBy: "spinForPanic").count - 1
        if spinning < 3 { missing.append("spinForPanic in bt of CPUs 1 to 3") }
        return missing.isEmpty ? [] : ["\(isa): the debugger after a panic lacks \(missing):\n\(session)\n\(names)"]
    }

    /// `debugBreak` without a panic, and `c`, after which the kernel goes on.
    private static func debugAndGoOn(_ machine: Machine) -> [String] {
        let isa = machine.isa
        do {
            let text = try machine.converse(
                kernel: "build/\(isa)/image/kernel", settings: "kane.test=\"break\"\n",
                steps: [(after: "db> ", send: "cpus\r"), (after: "db> ", send: "threads\r"), (after: "db> ", send: "c\r")],
                ending: "KaneBSD: halted", timeout: .seconds(120))
            var expected = ["debugger on CPU 0", "went on after the debugger", "test each CPU runs threads: passed",
                            "test memory on 4 CPUs: passed", "threads on 4 CPUs"]
            for cpu in 1...3 { expected += ["CPU \(cpu): stopped at 0x", " spinner \(cpu) state 1 on CPU \(cpu)"] }
            let missing = expected.filter { !text.contains($0) }
            return missing.isEmpty && !text.contains("panic: ") && !text.contains("FAILED")
                ? [] : ["\(isa): going on lacks \(missing):\n\(text)"]
        } catch {
            return ["\(isa): the debugger without a panic: \((error as? Failure)?.message ?? "\(error)")"]
        }
    }

    /// Two CPUs panic at once: one report, and the other stands.
    private static func twoAtOnce(_ machine: Machine) -> [String] {
        let isa = machine.isa
        let text: String
        do {
            text = try machine.converse(
                kernel: "build/\(isa)/image/kernel", settings: "kane.test=\"two\"\ndebug.kane.debugger=\"1\"\n",
                steps: [(after: "db> ", send: "cpus\r"), (after: "db> ", send: "halt\r")],
                ending: "halted\n", timeout: .seconds(120))
        } catch {
            return ["\(isa): two panics at once: \((error as? Failure)?.message ?? "\(error)")"]
        }
        let reports = text.components(separatedBy: "panic: ").count - 1
        let stopped = text.components(separatedBy: ": stopped at 0x").count - 1
        let whole = reports == 1 && text.contains("panic: test: two CPUs panic at once\n")
            && text.contains(PanicReport.end) && !text.contains("panic during a panic") && stopped == 3
        return whole ? [] : ["\(isa): two panics at once gave \(reports) reports, \(stopped) CPUs stopped:\n\(text)"]
    }

    /// Boots each ISA's kernel once for each way, all side by side.
    static func run(_ isas: [ISA]) throws {
        let boots = isas.flatMap { isa in all.map { (isa: isa, test: $0, machine: Machine(isa: isa, name: "panic-\($0.name)")) } }
        for boot in boots { try boot.machine.lock() }
        let talkers = isas.map { isa in (isa: isa, panic: Machine(isa: isa, name: "debugger-panic"),
                                         goOn: Machine(isa: isa, name: "debugger-break"),
                                         two: Machine(isa: isa, name: "debugger-two")) }
        for talker in talkers {
            try talker.panic.lock()
            try talker.goOn.lock()
            try talker.two.lock()
        }
        let endings = Mutex<[String: Result<Machine.Ending, Failure>]>([:])
        DispatchQueue.concurrentPerform(iterations: boots.count) { index in
            let (isa, test, machine) = boots[index]
            let ending: Result<Machine.Ending, Failure>
            do {
                ending = .success(try machine.boot(
                    kernel: "build/\(isa)/image/kernel",
                    settings: "kane.test=\"\(test.name)\"\n" + (test.dumped.isEmpty ? "" : "debug.kane.dump_memory=\"64\"\n"),
                    from: "KaneBSD: hello", to: "KaneBSD: halted", timeout: .seconds(120)))
            } catch {
                ending = .failure(error as? Failure ?? Failure(message: "\(error)"))
            }
            endings.withLock { $0["\(isa) \(test.name)"] = ending }
        }

        let found = endings.withLock { $0 }
        var failures: [String] = []
        for isa in isas {
            for test in all {
                switch found["\(isa) \(test.name)"]! {
                case .failure(let failure):
                    failures.append("\(isa): the '\(test.name)' kernel: \(failure.message)")
                case .success(.reached(let text)):
                    failures.append("\(isa): the '\(test.name)' kernel did not panic:\n\(text)")
                case .success(.panicked(let report, let dump)):
                    let text = symbolise(report, kernel: "build/\(isa)/image/kernel", isa: isa) + "\n"
                    let missing = test.expected.filter { !text.contains($0) }
                    if !missing.isEmpty { failures.append("\(isa): the '\(test.name)' panic lacks \(missing):\n\(text)") }
                    if !test.dumped.isEmpty { failures += check(dump: dump, of: test, isa: isa) }
                }
            }
        }
        let conversations = Mutex<[String]>([])
        DispatchQueue.concurrentPerform(iterations: 3 * talkers.count) { index in
            let talker = talkers[index / 3]
            let found = index % 3 == 0 ? debugAfterPanic(talker.panic)
                : index % 3 == 1 ? debugAndGoOn(talker.goOn) : twoAtOnce(talker.two)
            conversations.withLock { $0 += found }
        }
        failures += conversations.withLock { $0 }
        if !failures.isEmpty { throw Failure(message: failures.joined(separator: "\n\n")) }
        for isa in isas {
            print("panics on \(isa): \(all.map(\.name).joined(separator: ", ")) as expected")
            print("crash dump, debugger and two panics at once on \(isa): as expected")
        }
    }
}
