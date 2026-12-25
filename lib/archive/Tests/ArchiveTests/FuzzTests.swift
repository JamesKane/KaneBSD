// SPDX-License-Identifier: BSD-2-Clause
// Hostile archives: good ones damaged, with and without their checksums put right. The
// reader gives entries or a defect. A trap ends the tests; after the seed has been said.
//
//   KANE_FUZZ_SECONDS  how long (3)
//   KANE_FUZZ_SEED     the seed (from the clock)
//   KANE_FUZZ_CASE     run this case only
//   KANE_FUZZ_TRACE    say each case before it runs, to find the one that traps
import Foundation
import Testing
@testable import Archive

private func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }

/// SplitMix64: the same numbers from the same seed on each machine.
private struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var word = state
        word = (word ^ word >> 30) &* 0xbf58_476d_1ce4_e5b9
        word = (word ^ word >> 27) &* 0x94d0_49bb_1331_11eb
        return word ^ word >> 31
    }
    mutating func below(_ count: Int) -> Int { count <= 0 ? 0 : Int(next() % UInt64(count)) }
    mutating func chance(_ oneIn: Int) -> Bool { below(oneIn) == 0 }
}

private func seeds() -> [[UInt8]] {
    let data = [UInt8](repeating: 7, count: 700)
    let long = [UInt8](repeating: UInt8(ascii: "a"), count: 300)
    return [
        file("./") { $0.type = "5" } + file("d/") { $0.type = "5" } + file("d/f", data) + endMark,
        extended([("path", long), ("size", Array("700".utf8)), ("mtime", Array("-5.25".utf8))]) + file("s", data)
            + file("d/l") { $0.type = "2"; $0.link = "x/../y" } + endMark,
        extended([("linkpath", long), ("uid", Array("12".utf8))]) + file("h") { $0.type = "1"; $0.link = "d/f" }
            + file("c") { $0.type = "3"; $0.major = 3 } + file("g", Array("9 uid=1\n".utf8)) { $0.type = "g" } + endMark,
        file("n") { $0.prefix = "p/q"; $0.raw = [(108, [0x80, 0, 0, 0, 0, 0, 1, 2])] } + endMark,
    ]
}

/// Puts the checksum of each block that looks like a header right.
private func fixChecksums(_ bytes: inout [UInt8]) {
    var at = 0
    while at + 512 <= bytes.count {
        if Array(bytes[at + 257..<at + 262]) == Array("ustar".utf8) {
            bytes.replaceSubrange(at..<at + 512, with: seal(Array(bytes[at..<at + 512])))
        }
        at += 512
    }
}

private func damage(_ bytes: inout [UInt8], _ random: inout Random) {
    for _ in 0..<1 + random.below(random.chance(4) ? 40 : 4) {
        if bytes.isEmpty { return }
        // Headers and records are where the reader decides.
        let block = random.below(bytes.count / 512 + 1) * 512
        var at = block + random.below(random.chance(2) ? 512 : 64)
        if random.chance(3) { at = block + [0, 100, 108, 116, 124, 136, 148, 156, 157, 257, 329, 337, 345][random.below(13)] }
        if at >= bytes.count { at = random.below(bytes.count) }
        switch random.below(8) {
        case 0: bytes[at] ^= 1 << random.below(8)
        case 1: bytes[at] = UInt8(truncatingIfNeeded: random.next())
        case 2: bytes[at] = [0, 0x20, 0x2f, 0x2e, 0x3d, 0x0a, 0x80, 0xff, 0x31, 0x37, 0x39][random.below(11)]
        case 3:
            let count = 1 + random.below(min(64, bytes.count))
            let from = random.below(bytes.count - count + 1), to = random.below(bytes.count - count + 1)
            bytes.replaceSubrange(to..<to + count, with: Array(bytes[from..<from + count]))
        case 4: if random.chance(4) { bytes.removeLast(bytes.count - at) }
        case 5:
            let value: [UInt8] = random.chance(2) ? Array("77777777777".utf8) : [0x80] + [UInt8](repeating: 0xff, count: 10)
            bytes.replaceSubrange(at..<min(at + value.count, bytes.count), with: value)
        case 6: bytes.insert(contentsOf: [UInt8](repeating: UInt8(truncatingIfNeeded: random.next()), count: 512), at: block < bytes.count ? block : 0)
        default: if at + 512 <= bytes.count { bytes.removeSubrange(at..<at + 512) }
        }
    }
}

@Test func damagedArchives() {
    let environment = ProcessInfo.processInfo.environment
    let seed = environment["KANE_FUZZ_SEED"].flatMap { UInt64($0) } ?? UInt64(Date().timeIntervalSince1970 * 1000)
    let seconds = environment["KANE_FUZZ_SECONDS"].flatMap { Double($0) } ?? 3
    let only = environment["KANE_FUZZ_CASE"].flatMap { UInt64($0) }
    let isTraced = environment["KANE_FUZZ_TRACE"] != nil
    say("archive fuzz: seed \(seed)")
    let good = seeds()
    for bytes in good { #expect(throws: Never.self) { try read(bytes) } }
    let end = Date().addingTimeInterval(seconds)
    var number: UInt64 = 0, whole = 0, refused = 0
    while only != nil || Date() < end {
        var random = Random(state: seed &+ (only ?? number) &* 0x2545_f491_4f6c_dd1d)
        var bytes = good[random.below(good.count)]
        damage(&bytes, &random)
        if !random.chance(8) { fixChecksums(&bytes) }
        if isTraced { say("archive fuzz: case \(only ?? number)") }
        do throws(ArchiveError) {
            let entries = try read(bytes, room: random.chance(4) ? random.below(300) : 1024)
            // Nothing outside the archive: an entry is at least its header.
            #expect(entries.count <= bytes.count / 512)
            #expect(entries.allSatisfy { $0.data.count <= bytes.count })
            whole += 1
        } catch {
            refused += 1
        }
        if only != nil { break }
        number += 1
    }
    say("archive fuzz: \(number) cases, \(whole) read, \(refused) refused")
}
