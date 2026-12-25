// SPDX-License-Identifier: BSD-2-Clause
// The directory against a plain list of names, with random operations, and readers that
// keep a cookie while others make and remove.
import KernelFoundation
import Maps
import Testing
@testable import TmpFsDirectory

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var word = state
        word = (word ^ word >> 30) &* 0xbf58_476d_1ce4_e5b9
        word = (word ^ word >> 27) &* 0x94d0_49bb_1331_11eb
        return word ^ word >> 31
    }
}

private func span<R>(_ name: [UInt8], _ body: (RawSpan) -> R) -> R {
    name.withUnsafeBytes { body(RawSpan(_unsafeBytes: $0)) }
}

private func copy(_ bytes: RawSpan) -> [UInt8] {
    (0..<bytes.byteCount).map { bytes.load(fromByteOffset: $0, as: UInt8.self) }
}

/// Pairs of names with the same hash, found by trying: what a directory must keep apart.
private func colliding() -> [[UInt8]] {
    var seen: [UInt32: [UInt8]] = [:]
    var found: [[UInt8]] = []
    var number = 0
    while found.count < 16 {
        let name = Array("c\(number)".utf8)
        let hash = span(name) { Directory.hash($0) }
        if let other = seen[hash] { found += [other, name] } else { seen[hash] = name }
        number += 1
    }
    return found
}

private struct Reader {
    var cookie: UInt64 = 0
    var seen: Set<[UInt8]> = []
    /// The names that were there at its start and have not been away since.
    var stayed: Set<[UInt8]>
}

@Test func againstAList() throws {
    let collisions = colliding()
    for seed in 0..<40 as Range<UInt64> {
        var random = Random(state: seed)
        var directory = Directory()
        var model: [[UInt8]: (id: UInt64, cookie: UInt64)] = [:]
        var readers: [Reader] = []
        var id: UInt64 = 1
        func name() -> [UInt8] {
            switch Int.random(in: 0..<10, using: &random) {
            case 0: collisions.randomElement(using: &random)!
            case 1: [UInt8](repeating: UInt8.random(in: 0x61...0x63, using: &random), count: 255)
            default: Array("n\(Int.random(in: 0..<200, using: &random))".utf8)
            }
        }
        for _ in 0..<3000 {
            let wanted = name()
            switch Int.random(in: 0..<11, using: &random) {
            case 10:
                // A rename within the directory: the entry keeps its node.
                let other = name()
                guard model[other] == nil, let entry = model.removeValue(forKey: wanted) else { continue }
                var removed = RemovedEntries<Dirent>()
                #expect(directory.remove(entry.cookie, into: &removed))
                #expect(span(other) { directory.insert(renaming: &removed, to: $0) })
                let found = span(other) { directory.find($0) }
                #expect(found?.id == entry.id && removed.isEmpty)
                model[other] = (entry.id, found?.cookie ?? 0)
                for index in readers.indices { readers[index].stayed.remove(wanted) }
            case 0, 1, 2, 3:
                if model[wanted] != nil { continue }
                id += 1
                var spares = try SpareNodes<Dirent>(1)
                let cookie = span(wanted) { directory.insert(Dirent(id: id, kind: 3, name: $0), &spares) }
                #expect(cookie >= 1 << 32 && !model.values.contains { $0.cookie == cookie })
                model[wanted] = (id, cookie)
            case 4, 5, 6:
                guard let entry = model.removeValue(forKey: wanted) else { continue }
                var removed = RemovedEntries<Dirent>()
                #expect(directory.remove(entry.cookie, into: &removed))
                for index in readers.indices { readers[index].stayed.remove(wanted) }
            case 7:
                let found = span(wanted) { directory.find($0) }
                #expect(found?.id == model[wanted]?.id && found?.cookie == model[wanted]?.cookie)
            case 8:
                if readers.count < 4 { readers.append(Reader(stayed: Set(model.keys))) }
            default:
                if readers.isEmpty { continue }
                let at = Int.random(in: 0..<readers.count, using: &random)
                var isAtEnd = false
                for _ in 0..<Int.random(in: 1...20, using: &random) {
                    guard let next = directory.entry(atOrAfter: readers[at].cookie) else {
                        isAtEnd = true
                        break
                    }
                    let name = copy(next.entry.name)
                    #expect(model[name]?.id == next.entry.id)
                    // A name that stayed is seen once.
                    if readers[at].stayed.contains(name) { #expect(!readers[at].seen.contains(name)) }
                    readers[at].seen.insert(name)
                    readers[at].cookie = next.cookie + 1
                }
                if isAtEnd {
                    #expect(readers[at].stayed.isSubset(of: readers[at].seen), "seed \(seed)")
                    readers.remove(at: at)
                }
            }
            #expect(directory.count == model.count)
        }
        // All of it, in order of the cookies.
        var cookie: UInt64 = 0
        var listed: [[UInt8]: (UInt64, UInt64)] = [:]
        while let next = directory.entry(atOrAfter: cookie) {
            listed[copy(next.entry.name)] = (next.entry.id, next.cookie)
            cookie = next.cookie + 1
        }
        #expect(listed.count == model.count && listed.allSatisfy { model[$0.key]! == $0.value })
        _ = consume directory
        #expect(Heap.live == 0, "seed \(seed)")
    }
}

@Test func stocksHash() {
    // FNV-1 from the offset basis plus the length, as `fnv_32_buf` gives it, in 30 bits.
    #expect(span([]) { Directory.hash($0) } == 0x811c_9dc5 & 0x3fff_ffff)
    let expected = ((0x811c_9dc5 &+ 1) &* 0x0100_0193 as UInt32) ^ 0x61
    #expect(span([0x61]) { Directory.hash($0) } == expected & 0x3fff_ffff)
}

@Test func options() throws {
    var options = Options()
    func set(_ name: String, _ value: String) throws(Errno) {
        var defect: Errno? = nil
        span(Array(name.utf8)) { name in
            span(Array(value.utf8)) { value in
                do throws(Errno) { try options.set(name, value) } catch { defect = error }
            }
        }
        if let defect { throw defect }
    }
    try set("size", "64m")
    try set("inodes", "0x100")
    try set("maxfilesize", "010K")
    try set("uid", "1001")
    try set("gid", "7")
    try set("mode", "1777")
    try set("from", "tmpfs")
    try set("nomtime", "")
    #expect(options.size == 64 << 20 && options.nodes == 256 && options.maxFileSize == 8 << 10)
    #expect(options.user == 1001 && options.group == 7 && options.mode == 0o1777)
    for (name, value) in [("size", ""), ("size", "k"), ("size", "1x"), ("size", "-1"), ("size", "99999999999999999999"),
                          ("size", "18000000000000000000t"), ("uid", "0x10"), ("uid", "4294967296"), ("mode", "8"),
                          ("union", ""), ("nosymfollow", ""), ("sizes", "1")] {
        #expect(throws: Errno.EINVAL, "\(name)=\(value)") { try set(name, value) }
    }
}
