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
    /// Where it works so far.
    var isas: Set<ISA> = Set(ISA.allCases)

    static let all = [
        PanicTest(name: "panic", expected: [
            "panic: test: a panic on purpose, number 42\n", "  at Kernel/PanicTest.swift:", "panicOnPurpose",
            "kernel_main", PanicReport.end,
        ]),
        PanicTest(name: "stack", expected: [
            "panic: stack check failed\n", "__stack_chk_fail", "overrunStack", "kernel_main", PanicReport.end,
        ]),
        PanicTest(name: "locked", expected: [
            "panic: test: a panic with the console lock held\n", "panicForTest", "kernel_main", PanicReport.end,
        ]),
        PanicTest(name: "nested", expected: [PanicReport.nested]),
        PanicTest(name: "trap", expected: ["or a check of the compiler's\n", "breakSwiftRule", "kernel_main", PanicReport.end],
                  isas: [.amd64, .arm64]),
        PanicTest(name: "overflow", expected: ["panic: stack overflow\n", "overflowStack", PanicReport.end], isas: [.amd64, .arm64]),
    ]

    /// Boots each ISA's kernel once for each way, all side by side.
    static func run(_ isas: [ISA]) throws {
        let boots = isas.flatMap { isa in all.filter { $0.isas.contains(isa) }.map { (isa: isa, test: $0, machine: Machine(isa: isa, name: "panic-\($0.name)")) } }
        for boot in boots { try boot.machine.lock() }
        let endings = Mutex<[String: Result<Machine.Ending, Failure>]>([:])
        DispatchQueue.concurrentPerform(iterations: boots.count) { index in
            let (isa, test, machine) = boots[index]
            let ending: Result<Machine.Ending, Failure>
            do {
                ending = .success(try machine.boot(
                    kernel: "build/\(isa)/image/kernel", settings: "kane.test=\"\(test.name)\"\n",
                    from: "KaneBSD: hello", to: "KaneBSD: halted", timeout: .seconds(120)))
            } catch {
                ending = .failure(error as? Failure ?? Failure(message: "\(error)"))
            }
            endings.withLock { $0["\(isa) \(test.name)"] = ending }
        }

        let found = endings.withLock { $0 }
        var failures: [String] = []
        for isa in isas {
            for test in all where test.isas.contains(isa) {
                switch found["\(isa) \(test.name)"]! {
                case .failure(let failure):
                    failures.append("\(isa): the '\(test.name)' kernel: \(failure.message)")
                case .success(.reached(let text)):
                    failures.append("\(isa): the '\(test.name)' kernel did not panic:\n\(text)")
                case .success(.panicked(let report)):
                    let text = symbolise(report, kernel: "build/\(isa)/image/kernel", isa: isa) + "\n"
                    let missing = test.expected.filter { !text.contains($0) }
                    if !missing.isEmpty { failures.append("\(isa): the '\(test.name)' panic lacks \(missing):\n\(text)") }
                }
            }
        }
        if !failures.isEmpty { throw Failure(message: failures.joined(separator: "\n\n")) }
        for isa in isas {
            print("panics on \(isa): \(all.filter { $0.isas.contains(isa) }.map(\.name).joined(separator: ", ")) as expected")
        }
    }
}
