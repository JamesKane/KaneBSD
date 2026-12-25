// SPDX-License-Identifier: BSD-2-Clause
// A path taken apart (services/vfs/Path.swift), which needs no model: it is here since this
// package builds the file layer for the build machine.
import KernelFoundation
import Testing
@testable import Vfs

private func text(_ name: NameBytes) -> String {
    String(decoding: (0..<name.count).map { name.bytes[$0] }, as: UTF8.self)
}

private func with<R>(_ bytes: [UInt8], _ body: (RawSpan) throws(Errno) -> R) throws(Errno) -> R {
    do {
        return try bytes.withUnsafeBytes { raw in try body(RawSpan(_unsafeBytes: raw)) }
    } catch {
        throw error as! Errno
    }
}

/// The names of a path, each with a "$" if it is the last and a "/" if slashes follow it.
private func names(_ path: String) throws(Errno) -> [String] {
    var buffer = PathBuffer(repeating: 0)
    var cursor = try with(Array(path.utf8)) { bytes throws(Errno) in try PathCursor(bytes, into: &buffer) }
    var name = NameBytes(), found: [String] = []
    while let part = try cursor.next(buffer, into: &name) {
        found.append(text(name) + (part.isLast ? "$" : "") + (part.hasSlash ? "/" : ""))
    }
    return found
}

private func failure(_ body: () throws(Errno) -> Void) -> Errno? {
    do throws(Errno) {
        try body()
        return nil
    } catch {
        return error
    }
}

@Suite struct PathText {
    @Test func namesAndSlashes() throws {
        #expect(try names("") == [])
        #expect(try names("/") == [])
        #expect(try names("///") == [])
        #expect(try names("a") == ["a$"])
        #expect(try names("/a") == ["a$"])
        #expect(try names("a/") == ["a$/"])
        #expect(try names("//a///bb//") == ["a", "bb$/"])
        #expect(try names("./../x") == [".", "..", "x$"])
    }

    @Test func lengths() throws {
        let longest = String(repeating: "x", count: 255)
        #expect(try names(longest) == [longest + "$"])
        #expect(failure { () throws(Errno) in _ = try names(longest + "x") } == .ENAMETOOLONG)
        #expect(failure { () throws(Errno) in _ = try names(String(repeating: "a/", count: 511) + "a") } == nil)
        #expect(failure { () throws(Errno) in _ = try names(String(repeating: "a/", count: 512)) } == .ENAMETOOLONG)
        #expect(failure { () throws(Errno) in _ = try names("a\u{0}b") } == .EINVAL)
    }

    @Test func aLinkGoesInFront() throws {
        var buffer = PathBuffer(repeating: 0)
        var cursor = try with(Array("l/rest/".utf8)) { bytes throws(Errno) in try PathCursor(bytes, into: &buffer) }
        var name = NameBytes()
        _ = try cursor.next(buffer, into: &name)
        try with(Array("/x/y".utf8)) { link throws(Errno) in try cursor.prepend(link, into: &buffer) }
        #expect(cursor.isAbsolute(buffer))
        var found: [String] = []
        while let part = try cursor.next(buffer, into: &name) { found.append(text(name) + (part.hasSlash ? "/" : "")) }
        #expect(found == ["x", "y", "rest/"])
    }

    @Test func whatALinkMayAdd() throws {
        var buffer = PathBuffer(repeating: 0)
        var cursor = try with(Array("l/abc".utf8)) { bytes throws(Errno) in try PathCursor(bytes, into: &buffer) }
        var name = NameBytes()
        _ = try cursor.next(buffer, into: &name)
        // "/abc" is left, and with the zero 1024 bytes are all.
        for (count, wanted) in [(0, Errno.ENOENT), (1020, .ENAMETOOLONG)] {
            var copy = cursor
            #expect(failure { () throws(Errno) in
                try with([UInt8](repeating: 0x61, count: count)) { link throws(Errno) in
                    try copy.prepend(link, into: &buffer)
                }
            } == wanted)
        }
        try with([UInt8](repeating: 0x61, count: 1019)) { link throws(Errno) in try cursor.prepend(link, into: &buffer) }
        #expect(cursor.start == 1)
    }
}
