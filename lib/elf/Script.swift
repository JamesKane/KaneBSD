// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The first line of a script, as `exec_shell_imgact` of FreeBSD's sys/kern/imgact_shell.c
// takes it: `#!`, an interpreter, and the rest of the line as one argument.

public enum ShellLineError: Error, Equatable, BitwiseCopyable, Sendable {
    /// A script as the interpreter of a script.
    case nested
    case noInterpreter
    /// A name of 1024 bytes or more.
    case nameTooLong
    /// The line does not end within the first page, nor before the file does.
    case noEnd

    public var errno: Errno { self == .nameTooLong ? .ENAMETOOLONG : .ENOEXEC }
}

/// Places in the first page.
public struct ShellLine: Equatable, Sendable {
    public let interpreter: Range<Int>
    /// Nil: the line has none. It may have blanks within it.
    public let argument: Range<Int>?

    /// Nil when the file is no script. `page` is its first page, or as much as it has.
    /// `isInterpreter`: it is the interpreter of another script.
    public static func read(page: RawSpan, fileSize: UInt64, isInterpreter: Bool) throws(ShellLineError) -> ShellLine? {
        if byte(page, 0) != UInt8(ascii: "#") || byte(page, 1) != UInt8(ascii: "!") { return nil }
        if isInterpreter { throw .nested }
        let limit = Int(min(fileSize, pageBytes))
        func isBlank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 }
        func ends(_ c: UInt8) -> Bool { c == 0x0a || c == 0 }

        var at = 2
        while at < limit && isBlank(byte(page, at)) { at += 1 }
        let name = at
        while at < limit && !isBlank(byte(page, at)) && !ends(byte(page, at)) { at += 1 }
        let nameEnd = at
        if name >= nameEnd { throw .noInterpreter }
        // `MAXINTERP`.
        if nameEnd - name >= 1024 { throw .nameTooLong }
        while at < limit && isBlank(byte(page, at)) { at += 1 }
        let argument = at
        while at < limit && !ends(byte(page, at)) { at += 1 }
        if at == limit { throw .noEnd }
        var end = at
        while end > argument && isBlank(byte(page, end - 1)) { end -= 1 }
        return ShellLine(interpreter: name..<nameEnd, argument: end > argument ? argument..<end : nil)
    }
}
