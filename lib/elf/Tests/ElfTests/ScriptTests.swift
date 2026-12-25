// SPDX-License-Identifier: BSD-2-Clause
import Testing
@testable import Elf

private enum Read: Equatable {
    case none
    case line(String, String?)
    case refused(ShellLineError)
}

private func read(_ text: [UInt8], size: Int? = nil, nested: Bool = false) -> Read {
    let page = Array(text.prefix(4096))
    do throws(ShellLineError) {
        guard let line = try ShellLine.read(page: page.span.bytes, fileSize: UInt64(size ?? text.count),
                                            isInterpreter: nested) else { return .none }
        return .line(String(decoding: page[line.interpreter], as: UTF8.self),
                     line.argument.map { String(decoding: page[$0], as: UTF8.self) })
    } catch {
        return .refused(error)
    }
}
private func read(_ text: String, size: Int? = nil) -> Read { read(Array(text.utf8), size: size) }

@Test func scriptLines() {
    #expect(read("#!/bin/sh\n") == .line("/bin/sh", nil))
    #expect(read("#! \t/bin/sh \t \nrest") == .line("/bin/sh", nil))
    #expect(read("#!/bin/sh -e\n") == .line("/bin/sh", "-e"))
    // The rest of the line is one argument, with the blanks within it.
    #expect(read("#!/usr/bin/env  -S a  b \t\n") == .line("/usr/bin/env", "-S a  b"))
    #expect(read("#!/bin/sh x\n") == .line("/bin/sh", "x"))
    // A zero ends the line.
    #expect(read("#!/bin/sh\u{0}-e\n") == .line("/bin/sh", nil))
    #expect(read("#!/bin/sh -e\u{0}-x\n") == .line("/bin/sh", "-e"))
    // A carriage return is part of the name.
    #expect(read("#!/bin/sh\r\n") == .line("/bin/sh\r", nil))
    #expect(read("\u{7f}ELF") == .none)
    #expect(read("#") == .none)
    #expect(read("") == .none)
}

@Test func scriptDefects() {
    #expect(read("#!") == .refused(.noInterpreter))
    #expect(read("#! \n") == .refused(.noInterpreter))
    #expect(read("#!\u{0}/bin/sh\n") == .refused(.noInterpreter))
    // No newline before the file's end, though the page has zeros after it.
    #expect(read("#!/bin/sh") == .refused(.noEnd))
    #expect(read("#!/bin/sh -e") == .refused(.noEnd))
    // The size says where the file ends, not the bytes of the page.
    #expect(read("#!/bin/sh\n", size: 9) == .refused(.noEnd))
    #expect(read("#!/bin/sh", size: 10) == .line("/bin/sh", nil))
    #expect(read("#!/bin/sh\n", size: 1) == .refused(.noInterpreter))
    let name = String(repeating: "a", count: 1023)
    #expect(read("#!\(name)\n") == .line(name, nil))
    #expect(read("#!\(name)a\n") == .refused(.nameTooLong))
    // The line must end within the first page.
    let long = String(repeating: "b", count: 4096 - 6)
    #expect(read("#!sh \(long)\n") == .line("sh", long))
    #expect(read("#!sh \(long)b\n") == .refused(.noEnd))
    #expect(read(Array("#!/bin/sh\n".utf8), nested: true) == .refused(.nested))
    #expect(read(Array("plain".utf8), nested: true) == .none)
    #expect(ShellLineError.nameTooLong.errno == .ENAMETOOLONG)
    for error in [ShellLineError.nested, .noInterpreter, .noEnd] { #expect(error.errno == .ENOEXEC) }
}
