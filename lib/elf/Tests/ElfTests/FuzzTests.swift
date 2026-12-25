// SPDX-License-Identifier: BSD-2-Clause
// Hostile files: good ones with single changes and with many, and random bytes. The parser
// and the model must say the same of each, and nothing may trap: a trap ends the tests,
// after the seed has been said.
//
//   KANE_FUZZ_SECONDS  how long each of the two runs (3)
//   KANE_FUZZ_SEED     the seed (from the clock)
//   KANE_FUZZ_CASE     run this case only
//   KANE_FUZZ_TRACE    say each case before it runs, to find the one that traps
import Foundation
import Testing
@testable import Elf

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
    mutating func pick<T>(_ all: [T]) -> T { all[below(all.count)] }

    /// The values at which a check goes one way or the other.
    mutating func value(_ size: Int) -> UInt64 {
        let edges: [UInt64] = [0, 1, 2, 3, 4, 7, 8, 11, 12, 16, 55, 56, 57, 63, 64, 128, 129, 0x200, 0xfff, 0x1000, 0x1001,
                               4040, 4096, 4097, UInt64(size), UInt64(max(size, 1) - 1), UInt64(size + 1), 0x20_0000, 0x3f_ffff,
                               0x40_0000, 0x4000_0000, 0x8000_0000, 0xffff_fffd, 0xffff_ffff, 1 << 62, 1 << 63,
                               UInt64.max, UInt64.max - 0xfff, UInt64.max - 0x1000, UInt64.max - 55]
        return switch below(4) {
        case 0: next()
        case 1: pick(edges) &+ UInt64(bitPattern: Int64(below(17) - 8))
        default: pick(edges)
        }
    }
}

private func seeds() -> [File] {
    var plain = File()
    plain.headers = [.load(0, 0x20_0000, 0x1800), .load(0x2000, 0x20_2000, 0x200, 0x3000, flags: 6), .stack()]

    var dynamic = File()
    dynamic.type = 3
    dynamic.osABI = 0
    dynamic.entry = 0x1100
    let path = Array("/libexec/ld-elf.so.1".utf8) + [0]
    let notes = note("Xen", 7, [1]) + abiNote() + featureNote(1)
    dynamic.headers = [.programHeaders(0x40), .interpreter(0x300, UInt64(path.count)),
                       .load(0, 0, 0x1000), .load(0x1000, 0x1000, 0x100, 0x2100, flags: 6),
                       .note(0x400, UInt64(notes.count)), .stack(flags: 6, size: 0x8000)]
    dynamic.parts = [(0x300, path), (0x400, notes)]

    var far = File()
    far.osABI = 0
    far.headerOffset = 0x1200
    far.headers = [.load(0, 0x40_0000, 0x3000), .interpreter(0x1800, UInt64(path.count)), .note(0x2000, 0x60),
                   .note(0x2102, 0x40), .load(0x2010, 0x50_0010, 0x20, 0x40, flags: 6)]
    far.parts = [(0x1800, path), (0x2000, gnuNote([3, 14, 1, 0]) + featureNote(9)), (0x2102, abiNote(1_400_097))]

    var gnu = File()
    gnu.osABI = 0
    let tags = gnuNote([3, 8, 0, 1])
    gnu.headers = [.load(0, 0, 0x100), .note(0x200, UInt64(tags.count)), .load(0x1000, 0x2000, 0, 0x5000, flags: 6)]
    gnu.parts = [(0x200, tags)]
    return [plain, dynamic, far, gnu]
}

/// One change, where the parser decides something.
private func change(_ bytes: inout [UInt8], _ file: File, _ random: inout Random) {
    if bytes.isEmpty { return }
    let headers = Int(min(file.headerOffset, 0x2000))
    let noteOffsets = file.headers.filter { $0.type == 4 || $0.type == 3 }.map { Int($0.offset) }
    let (at, width): (Int, Int)
    switch random.below(8) {
    case 0, 1:
        (at, width) = random.pick([(0, 4), (4, 1), (5, 1), (6, 1), (7, 1), (8, 8), (16, 2), (18, 2), (20, 4), (24, 8),
                                   (32, 8), (48, 4), (54, 2), (56, 2)])
    case 2, 3, 4:
        let start = headers + 56 * random.below(file.headers.count)
        let field = random.pick([(0, 4), (4, 4), (8, 8), (16, 8), (32, 8), (40, 8), (48, 8)])
        (at, width) = (start + field.0, field.1)
    case 5, 6:
        if noteOffsets.isEmpty { (at, width) = (random.below(bytes.count), 1) }
        else { (at, width) = (random.pick(noteOffsets) + 4 * random.below(24), random.pick([1, 4])) }
    default:
        (at, width) = (random.below(bytes.count), random.pick([1, 2, 4, 8]))
    }
    if at + width > bytes.count { return }
    var value = random.value(bytes.count)
    if width == 4 && at >= headers && (at - headers) % 56 == 0 { value = UInt64(random.pick([0, 1, 3, 4, 6, 7, 0x6474_e551])) }
    if random.chance(4) {
        bytes[at + random.below(width)] ^= 1 << random.below(8)
    } else {
        bytes.replaceSubrange(at..<at + width, with: little(value, width))
    }
}

private struct Counts { var loaded = 0, refused = 0 }

private func compare(_ bytes: [UInt8], _ random: inout Random, _ number: UInt64, _ counts: inout Counts) -> Bool {
    let machine: ElfMachine = random.chance(8) ? random.pick([.arm64, .riscv64]) : .amd64
    let role: ElfRole = random.chance(5) ? .interpreter : .program
    let base: UInt64? = random.chance(6) ? random.value(bytes.count) & ~0xfff : nil
    let mine = run(bytes, machine, role: role, base: base)
    let theirs = modelled(bytes, machine, role: role, base: base)
    if case .loaded = mine { counts.loaded += 1 } else { counts.refused += 1 }
    if mine == theirs { return true }
    Issue.record("case \(number), \(machine), \(role), base \(base as Any): parser \(mine), model \(theirs)")
    return false
}

private func fuzz(_ name: String, _ make: (inout Random) -> [UInt8]) {
    let environment = ProcessInfo.processInfo.environment
    let seed = environment["KANE_FUZZ_SEED"].flatMap { UInt64($0) } ?? UInt64(Date().timeIntervalSince1970 * 1000)
    let seconds = environment["KANE_FUZZ_SECONDS"].flatMap { Double($0) } ?? 3
    let only = environment["KANE_FUZZ_CASE"].flatMap { UInt64($0) }
    let isTraced = environment["KANE_FUZZ_TRACE"] != nil
    say("\(name): seed \(seed)")
    let end = Date().addingTimeInterval(seconds)
    var number: UInt64 = 0
    var counts = Counts()
    while only != nil || Date() < end {
        var random = Random(state: seed &+ (only ?? number) &* 0x2545_f491_4f6c_dd1d)
        let bytes = make(&random)
        if isTraced { say("\(name): case \(only ?? number)") }
        if !compare(bytes, &random, only ?? number, &counts) { break }
        if only != nil { break }
        number += 1
    }
    say("\(name): \(number) cases, \(counts.loaded) loaded, \(counts.refused) refused")
}

@Test func changedFiles() {
    let good = seeds()
    for file in good {
        let bytes = file.bytes
        let machine: ElfMachine = .amd64
        #expect(run(bytes, machine) == modelled(bytes, machine))
        if case .refused = run(bytes, machine) { Issue.record("a seed is refused") }
    }
    fuzz("elf fuzz of changes") { random in
        let file = random.pick(good)
        var bytes = file.bytes
        // Mostly one change, so that the checks after the first are reached.
        for _ in 0..<(random.chance(3) ? 2 + random.below(6) : 1) { change(&bytes, file, &random) }
        if random.chance(8) { bytes.removeLast(random.below(bytes.count)) }
        return bytes
    }
}

@Test func randomBytes() {
    fuzz("elf fuzz of random bytes") { random in
        let count = random.pick([random.below(64), random.below(512), 4096, random.below(12000)])
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 8)
        while bytes.count < count {
            // Many zeros and small numbers, or no header would pass.
            let word = random.next()
            bytes += little(random.chance(2) ? word & 0x0707 : random.chance(2) ? 0 : word, 8)
        }
        bytes.removeLast(bytes.count - count)
        // Most get a header that passes, so that the rest is reached.
        if !random.chance(4) && count >= 64 {
            bytes.replaceSubrange(0..<7, with: [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1])
            bytes.replaceSubrange(16..<24, with: little(2 + UInt64(random.below(2)), 2) + little(62, 2) + little(1, 4))
            bytes.replaceSubrange(32..<40, with: little(random.chance(3) ? random.value(count) : 64, 8))
            bytes.replaceSubrange(54..<58, with: little(56, 2) + little(UInt64(random.below(random.chance(8) ? 200 : 9)), 2))
        }
        return bytes
    }
}

/// Lines of the bytes that matter, against a reading by other means.
@Test func randomScriptLines() {
    var random = Random(state: 0x5ce1_f00d)
    for _ in 0..<20_000 {
        var text = Array("#!".utf8)
        for _ in 0..<random.below(random.chance(50) ? 5000 : 20) {
            text.append(random.pick([0x20, 0x09, 0x0a, 0, 0x2f, 0x61, 0x62, 0x2d]))
        }
        if random.chance(100) { text.insert(contentsOf: [UInt8](repeating: 0x61, count: 1020 + random.below(8)), at: 2) }
        let size = random.chance(4) ? random.below(text.count + 3) : text.count
        let page = Array(text.prefix(4096))

        var expected: (String?, String?, ShellLineError?) = (nil, nil, nil)
        var file = Array(text.prefix(size))
        file += [UInt8](repeating: 0, count: max(0, min(size, 4096) - file.count))
        let visible = Array(file.prefix(4096).dropFirst(2))
        let line = Array(visible.prefix { $0 != 0x0a && $0 != 0 })
        let words = line.drop { $0 == 0x20 || $0 == 0x09 }
        let name = words.prefix { $0 != 0x20 && $0 != 0x09 }
        var rest = Array(words.dropFirst(name.count).drop { $0 == 0x20 || $0 == 0x09 })
        while rest.last == 0x20 || rest.last == 0x09 { rest.removeLast() }
        if name.isEmpty { expected.2 = .noInterpreter }
        else if name.count >= 1024 { expected.2 = .nameTooLong }
        else if line.count == visible.count { expected.2 = .noEnd }
        else { expected = (String(decoding: name, as: UTF8.self), rest.isEmpty ? nil : String(decoding: rest, as: UTF8.self), nil) }

        var actual: (String?, String?, ShellLineError?) = (nil, nil, nil)
        do throws(ShellLineError) {
            if let found = try ShellLine.read(page: page.span.bytes, fileSize: UInt64(size), isInterpreter: false) {
                actual.0 = String(decoding: page[found.interpreter], as: UTF8.self)
                actual.1 = found.argument.map { String(decoding: page[$0], as: UTF8.self) }
            }
        } catch {
            actual.2 = error
        }
        #expect(actual == expected, "\(text.prefix(40)) of \(size)")
        if actual != expected { break }
    }
}
