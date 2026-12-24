// SPDX-License-Identifier: BSD-2-Clause
import KBCore
import Testing

@Suite struct Panics {
    private let console = """
        KaneBSD: hello from Swift
          test ring: passed
        panic: stack check failed
          at Arch/Stack.swift:30
          backtrace:
            0xffffffff80201005
            0xffffffff80201100
        KaneBSD: stopped after a panic
        more

        """

    @Test func isCutOutOfTheConsole() throws {
        let report = try #require(PanicReport(console: console))
        #expect(report.isComplete)
        #expect(report.lines.first == "panic: stack check failed")
        #expect(report.lines.last == PanicReport.end)
        #expect(report.calls == [0xffff_ffff_8020_1004, 0xffff_ffff_8020_10ff])
    }

    @Test func isNotCompleteBeforeItsEnd() throws {
        let report = try #require(PanicReport(console: "panic: x\n  at a.swift:1\n    0xff"))
        #expect(!report.isComplete)
        #expect(report.lines == ["panic: x", "  at a.swift:1"])
        #expect(report.calls.isEmpty)
        #expect(PanicReport(console: "panic: x") == nil)
        #expect(PanicReport(console: "no trouble\n") == nil)
    }

    @Test func knowsAPanicDuringAPanic() throws {
        let report = try #require(PanicReport(console: "a\npanic during a panic, halting\n"))
        #expect(report.isComplete)
        #expect(report.lines == [PanicReport.nested])
    }

    @Test func writesNamesBesideTheAddresses() throws {
        let report = try #require(PanicReport(console: console))
        let text = report.symbolised([["f() at a.swift:3", "g() at a.swift:9"], []])
        #expect(text.contains("    0xffffffff80201005  f() at a.swift:3\n                        inlined into g() at a.swift:9\n"))
        #expect(text.contains("    0xffffffff80201100\n"))
    }

    @Test func readsTheSymbolizer() {
        let output = "$e1f\n/src/a.swift:3:5\n$e1g\n/src/b.swift:9:1\n\n_start\n??:0:0\n\n$e1h\n/src/<compiler-generated>:0:0\n\n"
        #expect(SymbolPlace.parse(output) == [
            [SymbolPlace(function: "$e1f", location: "/src/a.swift:3"), SymbolPlace(function: "$e1g", location: "/src/b.swift:9")],
            [SymbolPlace(function: "_start", location: nil)],
            [SymbolPlace(function: "$e1h", location: nil)],
        ])
    }
}
