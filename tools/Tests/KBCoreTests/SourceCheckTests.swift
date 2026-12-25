// SPDX-License-Identifier: BSD-2-Clause
@testable import KBCore
import Testing

@Suite struct SwiftSources {
    @Test func commentsAndStringsAreNotCode() {
        #expect(SwiftSource.codeOnly("a // unsafe\nb /* x /* y */ \n z */ c") == "a \nb \n c")
        #expect(SwiftSource.codeOnly(#"f("unsafe \(unsafe g(1)) \" x", 2)"#) == #"f("(unsafe g(1))", 2)"#)
        #expect(SwiftSource.codeOnly("\"\"\"\n say \"unsafe\"\n \"\"\" + a") == "\"\n\n\" + a")
    }

    @Test func unsafeLines() {
        let source = SwiftSource("""
            // unsafe
            let a = unsafe b + unsafe c
            @unsafe func d() {}
            @safe struct E: @unchecked Sendable {}
            nonisolated(unsafe) var f = 1
            @_unsafeSelfDependentResult borrow { g }
            let isUnsafe = "unsafe"
            """)
        #expect(source.unsafeLines == [2, 3, 4, 5, 6])
    }

    @Test func soundness() {
        #expect(SwiftSource("""
            struct A {
                func explained() {
                    // Sound: once for both.
                    let a = unsafe b
                    if a {
                        unsafe c()
                    }
                }

                /// Sound: above a line of its own.
                var short: Int { unsafe d }

                // Sound: this belongs to the next one only.
                func first() { unsafe e() }
                func second() { unsafe f() }

                @unsafe func declared() {}
                nonisolated(unsafe) var global = 1

                func not() {
                    let x = 1

                    unsafe g(x)
                }
            }
            """).unexplained == [15, 23])
    }

    @Test func importsAndRefusals() {
        let source = SwiftSource("""
            import A
            internal import B
            import struct C.D
            // import E
            struct F: OptionSet {}
            count.add(1, ordering: .relaxed)
            count.wrappingAdd(1, ordering: .relaxed)
            array.add(1)
            @_unsafeSelfDependentResult nonmutating mutate { x }
            @_unsafeSelfDependentResult mutate { x }
            nonmutating unsafeMutableAddress { x }
            """)
        #expect(source.imports.map(\.module) == ["A", "B", "C"])
        #expect(source.refused.map(\.line) == [5, 6, 9])
    }
}

@Suite struct SourceRules {
    let modules = KernelModule.parse("Low\t0\t\tCLow\tlow/a.swift\nHigh\t5\tLow\t\thigh/b.swift high/c.swift\n")!
    let sound = "// Sound: yes.\nunsafe x()"

    func faults(_ files: [String: String], _ rows: String = "") -> [String] {
        SourceChecks.faults(modules: modules, files: files, ceilings: "file\tlines\n" + rows)
    }

    @Test func ceilings() {
        #expect(faults(["low/a.swift": sound], "low/a.swift\t1").isEmpty)
        #expect(faults(["low/a.swift": sound]) == ["low/a.swift: 1 lines with unsafe code, and unsafe.tsv says 0"])
        #expect(faults(["low/a.swift": sound], "low/a.swift\t2") == ["low/a.swift: 1 lines with unsafe code, and unsafe.tsv says 2"])
        #expect(faults(["low/a.swift": "x()"], "low/gone.swift\t1") == ["unsafe.tsv: there is no low/gone.swift"])
        #expect(faults(["low/a.swift": "unsafe x()"], "low/a.swift\t1") == ["low/a.swift:1: no `Sound:` comment says why this is right"])
        // A layer with a ceiling of zero cannot be given another one.
        #expect(faults(["high/b.swift": sound], "high/b.swift\t1") == ["high/b.swift:2: unsafe code in L5, which has none"])
    }

    @Test func imports() {
        #expect(faults(["high/b.swift": "import Low\nimport Synchronization"]).isEmpty)
        #expect(faults(["low/a.swift": "import High"]) == ["low/a.swift:1: Low may not import High. Its CMakeLists.txt says what it may"])
        // Found by the compiler, because Low needs it, and still not High's to use.
        #expect(faults(["high/b.swift": "import CLow"]) == ["high/b.swift:1: High may not import CLow. Its CMakeLists.txt says what it may"])
        #expect(faults(["high/new.swift": ""]) == ["high/new.swift: belongs to no module, so nothing checks it"])
    }

    @Test func cSaysWhy() {
        #expect(SourceChecks.faults(inC: "/*\n * C, because x.\n */", path: "arch/a.c").isEmpty)
        #expect(SourceChecks.faults(inC: "/* x */\n/* C, because x. */", path: "arch/a.c").count == 1)
        #expect(SourceChecks.faults(inC: "/* C, because x. */", path: "arch/a.S").count == 1)
        #expect(SourceChecks.faults(inC: "/* C, because x. */", path: "services/a.h").isEmpty)
        #expect(SourceChecks.faults(inC: "/* C, because x. */", path: "services/a.c") == ["services/a.c: C and assembly code belong in arch/"])
    }
}
