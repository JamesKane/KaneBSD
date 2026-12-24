// SPDX-License-Identifier: BSD-2-Clause
import KBCore
import Testing

@Suite struct Transcripts {
    @Test func isCutOutOfTheConsole() {
        let console = "boot noise\nKB: begin\none\n\ntwo\nKB: end 3\nmore"
        #expect(Transcript(console: console) == Transcript(lines: ["one", "", "two"], status: 3))
    }

    @Test func waitsForAWholeStatus() {
        #expect(Transcript(console: "KB: begin\none\nKB: end 12") == nil)
        #expect(Transcript(console: "KB: begin\none\n") == nil)
        #expect(Transcript(console: "nothing") == nil)
    }

    @Test func keepsALastLineWithNoNewline() {
        #expect(Transcript(console: "KB: begin\noneKB: end 0\n") == Transcript(lines: ["one"], status: 0))
    }

    @Test func findsTheFirstDifference() {
        let stock = Transcript(lines: ["a", "b"], status: 0)
        #expect(stock.difference(from: stock) == nil)
        #expect(Transcript(lines: ["a"], status: 0).difference(from: stock)?.contains("line 2") == true)
        #expect(Transcript(lines: ["a", "b", "c"], status: 0).difference(from: stock)?.contains("line 3") == true)
        #expect(Transcript(lines: ["a", "b"], status: 1).difference(from: stock)?.contains("status") == true)
    }
}

@Suite struct Manifests {
    @Test func replacesOneFileAndAddsAnother() {
        var manifest = Manifest(metalog: "#mtree 2.0\n./boot/kernel/kernel type=file size=9\n./boot type=dir\n./boot/kernel/kernel.x type=file\n")
        manifest.place("/k", at: "./boot/kernel/kernel", mode: "0555")
        #expect(manifest.text == """
            #mtree 2.0
            ./boot type=dir
            ./boot/kernel/kernel type=file uname=root gname=wheel mode=0555 contents=/k
            ./boot/kernel/kernel.x type=file

            """)
    }
}

@Suite struct Measurements {
    @Test func groupsProgramsByName() {
        let measurement = Measurement(trace: "ready\n\nsyscall|read|sh\nsyscall|read|cat\nsyscall|close|sh\nmodule|a|b|kld\n")
        #expect(measurement.list("syscall") == "close\tsh\nread\tcat sh\n")
        #expect(measurement.list("module") == "a|b\tkld\n")
        #expect(measurement.list("device") == "")
    }

    @Test func takesIoctlsApart() {
        #expect(describeIoctl("0x40087468") == "0x40087468 _IOR('t', 104, 8)")  // TIOCGWINSZ
        #expect(describeIoctl("c0206921") == "0xc0206921 _IOWR('i', 33, 32)")  // SIOCGIFADDR
        #expect(describeIoctl("20006601") == "0x20006601 _IO('f', 1, 0)")  // FIOCLEX
    }
}
