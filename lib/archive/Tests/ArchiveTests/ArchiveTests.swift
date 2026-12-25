// SPDX-License-Identifier: BSD-2-Clause
import Testing
@testable import Archive

private func expectDefect(_ defect: ArchiveError, _ archive: [UInt8], _ what: Comment) {
    do throws(ArchiveError) {
        _ = try read(archive)
        Issue.record("read, not refused: \(what)")
    } catch {
        #expect(error == defect, what)
    }
}

@Test func theKindsOfEntry() throws {
    let data = Array("hello\n".utf8)
    var archive = file("./") { $0.type = "5"; $0.mode = 0o755 }
    archive += file("./dir/") { $0.type = "5"; $0.mode = 0o1777; $0.user = 5; $0.group = 6; $0.modified = 1234 }
    archive += file("./dir/file", data) { $0.mode = 0o4755 }
    archive += file("dir/hard") { $0.type = "1"; $0.link = "./dir/file" }
    archive += file("dir/soft") { $0.type = "2"; $0.link = "../x//y/" }
    archive += file("dir/char") { $0.type = "3"; $0.major = 1; $0.minor = 3 }
    archive += file("dir/block") { $0.type = "4"; $0.major = 8; $0.minor = 1 }
    archive += file("dir/fifo") { $0.type = "6" }
    // Before `ustar` had types.
    archive += file("old/") { $0.raw = [(156, [0])] }
    archive += file("older", data) { $0.raw = [(156, [0])] }
    archive += file("contiguous", data) { $0.type = "7" }
    let entries = try read(archive + endMark)
    #expect(entries.map(\.path) == ["", "dir", "dir/file", "dir/hard", "dir/soft", "dir/char", "dir/block", "dir/fifo",
                                    "old", "older", "contiguous"])
    #expect(entries.map(\.kind) == [.directory, .directory, .file, .hardLink, .symbolicLink, .characterDevice,
                                    .blockDevice, .fifo, .directory, .file, .file])
    #expect(entries[1].mode == 0o1777 && entries[1].user == 5 && entries[1].group == 6)
    #expect(entries[1].modified == ArchiveTime(seconds: 1234) && entries[1].accessed == entries[1].modified)
    #expect(entries[2].mode == 0o4755 && entries[2].data == data)
    #expect(entries[3].link == "dir/file" && entries[3].data.isEmpty)
    #expect(entries[4].link == "../x//y/")
    #expect(entries[5].major == 1 && entries[5].minor == 3)
    #expect(entries[6].major == 8 && entries[6].minor == 1)
    #expect(entries[9].data == data && entries[10].data == data)
    // What is no device has no numbers.
    #expect(entries[2].major == 0 && entries[2].minor == 0)
}

@Test func longNames() throws {
    // The longest that `ustar` itself holds: 155, a slash, and 100.
    let prefix = String(repeating: "p", count: 155), name = String(repeating: "n", count: 100)
    let link = String(repeating: "l", count: 100)
    var archive = file(name) { $0.prefix = prefix; $0.type = "2"; $0.link = link }
    // Longer ones come in an extended header, which holds over the next entry only.
    let long = (0..<4).map { _ in String(repeating: "d", count: 200) }.joined(separator: "/")
    let target = String(repeating: "t", count: 1023)
    archive += extended([("path", Array(long.utf8)), ("linkpath", Array(target.utf8))])
    archive += file("cut") { $0.type = "2"; $0.link = "cut"; $0.prefix = "not this" }
    archive += file("after") { $0.type = "2"; $0.link = "a" }
    let entries = try read(archive + endMark)
    #expect(entries.map(\.path) == [prefix + "/" + name, long, "after"])
    #expect(entries.map(\.link) == [link, target, "a"])
}

@Test func roomForTheName() throws {
    let archive = file("abcd/efgh") + endMark
    #expect(try read(archive, room: 9)[0].path == "abcd/efgh")
    do throws(ArchiveError) {
        _ = try read(archive, room: 8)
        Issue.record("a name in too little room")
    } catch {
        #expect(error == .name)
    }
}

@Test func extendedValues() throws {
    var archive = extended([("size", Array("6".utf8)), ("uid", Array("3000000000".utf8)), ("gid", Array("70000".utf8)),
                            ("mtime", Array("1700000000.000000123".utf8)), ("atime", Array("-1.5".utf8)),
                            ("ctime", Array("1".utf8)), ("uname", Array("root".utf8)),
                            ("SCHILY.devmajor", Array("4000000".utf8)), ("SCHILY.devminor", Array("9".utf8))])
    // The header's size is what did not fit.
    var header = Header()
    header.name = "f"
    header.size = 0
    archive += header.bytes + padded(Array("abcdef".utf8))
    archive += extended([("SCHILY.devmajor", Array("4000000".utf8))])
    archive += file("c") { $0.type = "3"; $0.minor = 2 }
    // An empty value takes one back.
    archive += extended([("uid", Array("9".utf8)), ("uid", [])])
    archive += file("g") { $0.user = 4 }
    // A global header says nothing that we take.
    archive += file("global", Array("13 uid=12345\n".utf8)) { $0.type = "g" }
    archive += file("h") { $0.user = 4 }
    let entries = try read(archive + endMark)
    #expect(entries.map(\.path) == ["f", "c", "g", "h"])
    #expect(entries[0].data == Array("abcdef".utf8))
    #expect(entries[0].user == 3_000_000_000 && entries[0].group == 70000)
    #expect(entries[0].modified == ArchiveTime(seconds: 1_700_000_000, nanoseconds: 123))
    #expect(entries[0].accessed == ArchiveTime(seconds: -2, nanoseconds: 500_000_000))
    #expect(entries[1].major == 4_000_000 && entries[1].minor == 2)
    #expect(entries[2].user == 4 && entries[3].user == 4)
}

@Test func numbersInBase256() throws {
    // 8 and 12 bytes, with the first bit set; a time may be negative.
    let big: [UInt8] = [0x80, 0, 0, 0, 0xff, 0xff, 0xff, 0xfe]
    let minusTwo = [UInt8](repeating: 0xff, count: 11) + [0xfe]
    let six = [0x80] + [UInt8](repeating: 0, count: 10) + [6]
    var header = Header()
    header.name = "f"
    header.raw = [(108, big), (116, big), (136, minusTwo), (124, six)]
    let entries = try read(header.bytes + padded(Array("sixsix".utf8)) + endMark)
    #expect(entries[0].user == 0xffff_fffe && entries[0].group == 0xffff_fffe)
    #expect(entries[0].modified.seconds == -2)
    #expect(entries[0].data.count == 6)
    // A size and an owner are not negative, and an owner has 32 bits.
    expectDefect(.number, file("f") { $0.raw = [(124, minusTwo)] } + endMark, "a negative size")
    expectDefect(.number, file("f") { $0.raw = [(108, [0x80, 0, 0, 1, 0, 0, 0, 0])] } + endMark, "a wide owner")
    expectDefect(.number, file("f") { $0.raw = [(136, [0x80, 1] + [UInt8](repeating: 0, count: 10))] } + endMark,
                 "more than 64 bits")
}

@Test func theOlderGnuHeader() throws {
    let archive = file("f") { $0.magic = "ustar  \u{0}"; $0.prefix = "123" } + endMark
    #expect(try read(archive)[0].path == "f")
}

@Test func defects() {
    let one = file("f", [UInt8](repeating: 1, count: 600))
    expectDefect(.truncated, [], "nothing")
    expectDefect(.truncated, one, "no end mark")
    expectDefect(.truncated, Array(one[0..<1024]), "half the data")
    expectDefect(.truncated, Array(one[0..<100]), "half a header")
    var damaged = one + endMark
    damaged[0] ^= 1
    expectDefect(.checksum, damaged, "a name that changed")
    expectDefect(.magic, file("f") { $0.magic = "tar" } + endMark, "no ustar")
    expectDefect(.number, file("f") { $0.raw = [(100, Array("0009".utf8))] } + endMark, "a digit 9")
    expectDefect(.number, file("f") { $0.raw = [(100, Array("1 1".utf8))] } + endMark, "two numbers")
    expectDefect(.truncated, file("f") { $0.size = 1 << 32 } + endMark, "a size beyond the archive")
    expectDefect(.name, file("a/../../b") + endMark, "a way out")
    expectDefect(.name, file("..") + endMark, "the parent")
    expectDefect(.name, file("h") { $0.type = "1"; $0.link = "../x" } + endMark, "a link out")
    expectDefect(.name, file("h") { $0.type = "1"; $0.link = "./" } + endMark, "a link to the top")
    expectDefect(.name, extended([("path", [0x61, 0, 0x62])]) + file("f") + endMark, "a zero in a name")
    for type: Character in ["S", "L", "K", "V", "M", "z"] {
        expectDefect(.type(type.asciiValue!), file("f") { $0.type = type } + endMark, "type \(type)")
    }
    expectDefect(.sparse, extended([("GNU.sparse.major", [0x31])]) + file("f") + endMark, "holes")
    expectDefect(.extendedHeader, extended([("uid", [0x31])]) + endMark, "an extended header of nothing")
    for (text, what) in [("5 a=b", "no newline"), ("0 a=b\n", "no length"), ("99 a=b\n", "too long a length"),
                         ("6 =bc\n", "no key"), ("6 abc\n", "no equals sign"), (" a=b\n", "no digits"),
                         ("6a=bc\n", "no space")] {
        expectDefect(.extendedHeader, file("x", Array(text.utf8)) { $0.type = "x" } + file("f") + endMark, "\(what)")
    }
    for value in ["", "x", "-", "1.x", "99999999999999999999"] where !value.isEmpty {
        expectDefect(.number, extended([("mtime", Array(value.utf8))]) + file("f") + endMark, "time \(value)")
    }
    expectDefect(.number, extended([("uid", Array("4294967296".utf8))]) + file("f") + endMark, "a wide uid")
    expectDefect(.truncated, extended([("size", Array("18446744073709551615".utf8))]) + file("f") + endMark,
                 "a size of all ones")
}

/// An error ends the reader.
@Test func nothingAfterADefect() {
    var archive = file("a") + file("b") { $0.magic = "no" } + file("c")
    archive += endMark
    archive.withUnsafeBytes { bytes in
        var reader = ArchiveReader(RawSpan(_unsafeBytes: bytes))
        var names = 0, defects = 0
        for _ in 0..<5 {
            do throws(ArchiveError) {
                if let _ = try reader.next() { names += 1 }
            } catch {
                defects += 1
            }
        }
        #expect(names == 1 && defects == 1)
    }
}
