// SPDX-License-Identifier: BSD-2-Clause
// Archives for the tests, byte by byte as POSIX lays them out.
import Testing
@testable import Archive

struct Header {
    var name = "f"
    var mode: UInt64 = 0o644
    var user: UInt64 = 0
    var group: UInt64 = 0
    var size: UInt64 = 0
    var modified: UInt64 = 0
    var type: Character = "0"
    var link = ""
    var magic = "ustar\u{0}00"
    var major: UInt64 = 0
    var minor: UInt64 = 0
    var prefix = ""
    /// Fields that are written as they are, over all else: where, and the bytes.
    var raw: [(Int, [UInt8])] = []

    var bytes: [UInt8] {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ at: Int, _ length: Int, _ text: String) {
            let utf8 = Array(text.utf8)
            precondition(utf8.count <= length, "a field that is too long: \(text)")
            block.replaceSubrange(at..<at + utf8.count, with: utf8)
        }
        func octal(_ at: Int, _ length: Int, _ value: UInt64) {
            let digits = String(value, radix: 8)
            put(at, length, String(repeating: "0", count: max(0, length - 1 - digits.count)) + digits)
        }
        put(0, 100, name)
        octal(100, 8, mode)
        octal(108, 8, user)
        octal(116, 8, group)
        octal(124, 12, size)
        octal(136, 12, modified)
        block[156] = type.asciiValue!
        put(157, 100, link)
        put(257, 8, magic)
        octal(329, 8, major)
        octal(337, 8, minor)
        put(345, 155, prefix)
        for (at, bytes) in raw { block.replaceSubrange(at..<at + bytes.count, with: bytes) }
        return seal(block)
    }
}

/// With its checksum.
func seal(_ header: [UInt8]) -> [UInt8] {
    var block = header
    block.replaceSubrange(148..<156, with: [UInt8](repeating: 0x20, count: 8))
    let sum = String(block.reduce(0) { $0 + Int($1) }, radix: 8)
    block.replaceSubrange(148..<156, with: Array((String(repeating: "0", count: 6 - sum.count) + sum).utf8) + [0, 0x20])
    return block
}

func padded(_ data: [UInt8]) -> [UInt8] {
    data + [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
}

func file(_ name: String, _ data: [UInt8] = [], _ change: (inout Header) -> Void = { _ in }) -> [UInt8] {
    var header = Header()
    header.name = name
    header.size = UInt64(data.count)
    change(&header)
    return header.bytes + padded(data)
}

/// An extended header with these records.
func extended(_ records: [(String, [UInt8])]) -> [UInt8] {
    var data: [UInt8] = []
    for (key, value) in records {
        let rest = key.utf8.count + value.count + 3
        var length = rest
        while String(length).count + rest != length { length = String(length).count + rest }
        data += Array("\(length) \(key)=".utf8) + value + [0x0a]
    }
    return file("PaxHeader", data) { $0.type = "x" }
}

let endMark = [UInt8](repeating: 0, count: 1024)

/// One entry, copied out of the archive.
struct Read: Equatable {
    var kind: EntryKind
    var path: String
    var link: String
    var mode: UInt16
    var user: UInt32
    var group: UInt32
    var modified: ArchiveTime
    var accessed: ArchiveTime
    var major: UInt32
    var minor: UInt32
    var data: [UInt8]
}

func copy(_ span: RawSpan) -> [UInt8] {
    (0..<span.byteCount).map { span.load(fromByteOffset: $0, as: UInt8.self) }
}

private func putPath(_ entry: borrowing ArchiveEntry, _ buffer: inout [UInt8], isLink: Bool) throws(ArchiveError)
    -> Int {
    var span = buffer.mutableSpan
    var bytes = span.mutableBytes
    return isLink ? try entry.linkPath(into: &bytes) : try entry.path(into: &bytes)
}

/// All of an archive, or the first defect.
func read(_ archive: [UInt8], room: Int = 1024) throws(ArchiveError) -> [Read] {
    var entries: [Read] = []
    var defect: ArchiveError? = nil
    archive.withUnsafeBytes { bytes in
        var reader = ArchiveReader(RawSpan(_unsafeBytes: bytes))
        var buffer = [UInt8](repeating: 0, count: room)
        do throws(ArchiveError) {
            while let entry = try reader.next() {
                var count = try putPath(entry, &buffer, isLink: false)
                let path = String(decoding: buffer[0..<count], as: UTF8.self)
                var link = String(decoding: copy(entry.linkText), as: UTF8.self)
                if entry.kind == .hardLink {
                    count = try putPath(entry, &buffer, isLink: true)
                    link = String(decoding: buffer[0..<count], as: UTF8.self)
                }
                entries.append(Read(
                    kind: entry.kind, path: path, link: link, mode: entry.mode, user: entry.user, group: entry.group,
                    modified: entry.modified, accessed: entry.accessed, major: entry.major, minor: entry.minor,
                    data: copy(entry.data)))
            }
            // Nothing more after the end.
            var isMore = false
            if let _ = try reader.next() { isMore = true }
            #expect(!isMore)
        } catch {
            defect = error
        }
    }
    if let defect { throw defect }
    return entries
}
