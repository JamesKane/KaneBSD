// SPDX-License-Identifier: BSD-2-Clause
import Testing
@testable import KBCore

@Suite struct ProbeParsing {
    @Test func limitedExpectationOverridesGeneral() throws {
        let probe = try Probe(parsing: """
            // claim: x
            // expect: error no such thing
            // expect[-Onone]: crash
            """)
        #expect(probe.expectation(.arm64, .size) == .error("no such thing"))
        #expect(probe.expectation(.arm64, .none) == .crash)
    }

    @Test func expectationDefaultsToCompiles() throws {
        #expect(try Probe(parsing: "// claim: x").expectation(.amd64, .none) == .compiles)
    }

    @Test func checksApplyOnlyInScope() throws {
        let probe = try Probe(parsing: "// claim: x\n// asm[riscv64,-Osize]: f amoadd.d a0")
        #expect(probe.checks(.riscv64, .size) == [.assembly(function: "f", text: "amoadd.d a0", present: true)])
        #expect(probe.checks(.riscv64, .none).isEmpty)
        #expect(probe.checks(.amd64, .size).isEmpty)
    }

    @Test(arguments: [
        "// expect: compiles",                 // no claim
        "// claim: x\n// no-symbl: swift_once", // misspelt
        "// claim: x\n// asm[mips]: f add",
        "// claim: x\n// asm: f",
        "// claim: x\n// expect: maybe",
    ])
    func refuses(_ source: String) {
        #expect(throws: Probe.ParseError.self) { try Probe(parsing: source) }
    }
}

@Suite struct Listings {
    let listing = ObjectListing(
        names: "probe\nswift_once\n",
        disassembly: "\n0000000000000000 <probe>:\n       0:      \tadd\tx0, x0, #0x1\n       4:      \tret\n")

    @Test func checks() {
        #expect(listing.failure(of: .symbol("swift_once")) == nil)
        #expect(listing.failure(of: .symbol("swift_twice")) != nil)
        #expect(listing.failure(of: .assembly(function: "probe", text: "add x0, x0", present: true)) == nil)
        #expect(listing.failure(of: .assembly(function: "probe", text: "ret", present: false)) != nil)
    }

    @Test func localLabelsAndRelocationsStayInTheFunction() {
        let listing = ObjectListing(names: "", disassembly: """
            0000000000000000 <probe>:
                   0:      \taddi\tsp, sp, -0x10

            0000000000000008 <.Lpcrel_hi0>:
                   8:      \tamoadd.d\tzero, a1, (a0)
            \t\t0000000000000008:  R_RISCV_CALL_PLT\tevent
            0000000000000000 <other>:
                   0:      \tret
            """)
        #expect(listing.failure(of: .assembly(function: "probe", text: "amoadd.d zero", present: true)) == nil)
        #expect(listing.failure(of: .assembly(function: "probe", text: "event", present: true)) == nil)
        #expect(listing.failure(of: .assembly(function: "probe", text: "ret", present: false)) == nil)
    }

    @Test func absenceInMissingFunctionFails() {
        #expect(listing.failure(of: .assembly(function: "gone", text: "call", present: false)) != nil)
    }
}

@Suite struct Serial {
    @Test func removesEscapesAndSpinners() {
        #expect(readableSerial("\u{1b}[2J\u{1b}[01;01Hab|\u{8}/\u{8}c\r\nd".utf8) == "abc\nd")
    }

    @Test func survivesATruncatedEscape() {
        #expect(readableSerial("ab\u{1b}[0".utf8) == "ab")
    }
}
