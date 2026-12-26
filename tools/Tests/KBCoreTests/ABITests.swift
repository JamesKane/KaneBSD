// SPDX-License-Identifier: BSD-2-Clause
@testable import KBCore
import Testing

@Suite struct ABIImport {
    @Test func list() throws {
        let list = try ABIList(parsing: """
            safe kevent   # why
            unnamed 0xc02069eb
            module One
            define _WANT
            sys/a.h
            constants Rights sys/a.h CAP_
            module Two
            sys/a.h
            """)
        #expect(list.safe == ["kevent"] && list.unnamed == [0xc02069eb])
        #expect(list.modules.map(\.name) == ["One", "Two"] && list.modules[1].headers == ["sys/a.h"])
        #expect(list.modules[0].families == [.init(name: "Rights", header: "sys/a.h", prefix: "CAP_")])
        #expect(throws: ParseError(line: 1, message: "no module yet")) { try ABIList(parsing: "sys/a.h") }
        #expect(throws: ParseError(line: 3, message: "sys/a.h is listed twice")) { try ABIList(parsing: "module M\nsys/a.h\nsys/a.h") }
    }

    @Test func licences() {
        #expect(licence(of: "/* SPDX-License-Identifier: BSD-3-Clause\n */") == "BSD-3-Clause")
        #expect(licence(of: " * Redistribution and use in source and\n * binary forms, with") == "BSD-2-Clause (by its text)")
        #expect(licence(of: "int x;") == "FreeBSD's COPYRIGHT (no text of its own)")
        // Refused: not permissive, or not recognised.
        #expect(licence(of: "/* SPDX-License-Identifier: GPL-2.0 */") == nil)
        #expect(licence(of: "the terms of the GNU General\n * Public License") == nil)
        #expect(licence(of: "Common Development and Distribution License") == nil)
        #expect(licence(of: "See the LICENSE file") == nil)
    }

    @Test func macros() {
        let dump = MacroDump(parsing: """
            # 1 "/s/sys/tty.h" 1
            #define TIOCA _IO('t', 1)
            #define CALL(x) x
            #define GONE 1
            #undef GONE
            # 5 "/s/sys/b.h" 2
            #define B 2
            """)
        #expect(dump.macros.map(\.name) == ["TIOCA", "B"])
        #expect(dump.macros.map(\.file) == ["/s/sys/tty.h", "/s/sys/b.h"])
        #expect(dump.macros.map(MacroDump.isIoctl) == [true, false])
    }

    @Test func layouts() {
        let layouts = RecordLayouts(parsing: """
            *** Dumping AST Record Layout
                     0 | struct outer
                 0:0-2 |   unsigned int bits
                     4 |   struct outer::(unnamed at t.h:6:29) named
                     4 |     int hidden
                     8 |   union outer::(anonymous at t.h:6:51)\(" ")
                     8 |     int shown
                    16 |   int (*)(void) call
                    24 |   char[] tail
                       | [sizeof=24, align=8]

            *** Dumping AST Record Layout
                     0 | struct outer::(unnamed at t.h:6:29)
                     0 |   int hidden
                       | [sizeof=4, align=4]
            """)
        #expect(layouts.records.map(\.name) == ["struct outer"])
        #expect(layouts.records.first?.fields.map(\.name) == ["named", "shown", "call", "tail"])
    }

    @Test func errors() {
        let source = ABISources.errno([("EAGAIN", 35), ("EWOULDBLOCK", 35), ("EIO", 5)], header: "sys/errno.h")
        #expect(source.contains("    case EAGAIN = 35\n    case EIO = 5\n"))
        #expect(source.contains("static var EWOULDBLOCK: Errno { .EAGAIN }\n"))
        #expect(source.contains("case .EIO: \"EIO\"\n") && !source.contains("case .EWOULDBLOCK"))
    }

    static let master = """
        ; a comment
        0\tAUE_NULL\tSYSMUX {
        \t\tint syscall(
        \t\t    int number,
        \t\t    ...
        \t\t);
        \t}
        3\tAUE_READ\tSTD|CAPENABLED {
        \t\tssize_t read(
        \t\t    int fd,
        \t\t    _Out_writes_bytes_(nbyte) void *buf,
        \t\t    size_t nbyte,
        \t\t);
        \t}
        11\tAUE_NULL\tOBSOL\texecv
        20\tAUE_GETPID\tSTD {
        \t\tpid_t getpid(void);
        \t}
        79\tAUE_GETGROUPS\tCOMPAT14 {
        \t\tint getgroups(
        \t\t    _In_reads_(n) _Contains_long_ const char * const *list
        \t\t);
        \t}
        189\tAUE_FSTAT\tCOMPAT11 {
        \t\tint fstat(int fd);
        \t}
        """

    @Test func syscalls() throws {
        let table = try SyscallTable(parsing: Self.master)
        #expect(table.entries.map(\.symbol) == ["read", "getpid", "freebsd14_getgroups", "freebsd11_fstat"])
        #expect(table.entries[0].arguments == [
            .init(name: "fd", type: "int", direction: .none), .init(name: "buf", type: "void *", direction: .output),
            .init(name: "nbyte", type: "size_t", direction: .none),
        ])
        #expect(table.entries[1].arguments.isEmpty)
        #expect(table.entries[2].arguments == [.init(name: "list", type: "const char * const *", direction: .input)])

        let header = "#define\tSYS_read\t3\n#define SYS_getpid 20\n#define SYS_freebsd14_getgroups 79\n#define SYS_freebsd11_fstat 189\n#define SYS_syscall 0"
        #expect(table.differences(fromHeader: header).isEmpty)
        #expect(table.differences(fromHeader: header + "\n#define SYS_new 600") == ["new is 600 in the header"])
        #expect(table.differences(fromHeader: String(header.dropFirst(19))) == ["read (3) is not in the header"])

        let source = ABISources.syscalls(table, oldest: 14)
        #expect(source.contains("case read = 3\n") && !source.contains("freebsd11_fstat"))
        #expect(source.contains("public let buf: UserOutput  // void *\n"))
        #expect(source.contains("case .read:\n            \"read\"\n"))
        #expect(source.contains("case .read:\n            3\n"))
        // One past the last number, the old calls' too.
        #expect(source.contains("public static var tableSize: UInt32 { 190 }"))
    }

    @Test func whatDiffersBetweenISAsIsConditional() {
        let source = ABISources.ioctls(["sys/a.h": [
            .amd64: [("SAME", 1), ("OTHER", 2)], .arm64: [("SAME", 1), ("OTHER", 3)], .riscv64: [("SAME", 1)],
        ]])
        #expect(source.contains("public enum A {\n    public static var SAME: Ioctl { Ioctl(rawValue: 0x1) }\n    #if arch(x86_64)\n"))
        #expect(source.components(separatedBy: "SAME").count == 2)
    }
}

private extension String {
    func components(separatedBy separator: String) -> [Substring] { split(separator: separator, omittingEmptySubsequences: false) }
}
