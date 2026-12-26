// SPDX-License-Identifier: BSD-2-Clause
import Synchronization
import Testing
@testable import KernelFoundation

// memory_allocate and memory_free are those of FoundationTests.swift, which refuses more
// than 1 MiB at once.

private final class Ended: Sendable { let count = Atomic<Int>(0) }
private struct Element: ~Copyable {
    var value: Int
    let ended: Ended
    deinit { ended.count.wrappingAdd(1, ordering: .relaxed) }
}

@Suite struct Tables {
    @Test func fillsAndRefusesMore() throws {
        var table = try Table<Int>(capacity: 3)
        #expect(table.count == 0 && table.capacity == 3)
        for value in 0..<3 { try table.append(value * 10) }
        #expect(throws: Errno.ENOSPC) { try table.append(30) }
        #expect(table.count == 3)
        table[1] += 1
        #expect(table[0] == 0 && table[1] == 11 && table[2] == 20)
    }

    @Test func emptyOne() throws {
        var table = try Table<Int>(capacity: 0)
        #expect(throws: Errno.ENOSPC) { try table.append(1) }
        let count = table.slice(first: 0, count: 5).count
        #expect(count == 0)
    }

    @Test func anEmptyOneHasAnEmptyRun() throws {
        var table = try Table<UInt8>(capacity: 0)
        let count = table.contiguousBytes.byteCount
        let writable = table.mutableContiguousBytes.byteCount
        #expect(count == 0 && writable == 0)
    }

    @Test func manyPieces() throws {
        // 24 bytes in each: 2048 to a piece, and the last piece is short.
        var table = try Table<(Int, Int, Int)>(capacity: 10_000)
        for value in 0..<10_000 { try table.append((value, value + 1, value + 2)) }
        for value in [0, 2047, 2048, 4095, 4096, 9999] { #expect(table[value] == (value, value + 1, value + 2)) }
    }

    @Test func slices() throws {
        var table = try Table<UInt32>(capacity: 40_000)
        for value in 0..<40_000 { try table.append(UInt32(value)) }
        // A slice cannot escape, so what `#expect` is told about it is taken out first.
        let slice = table.slice(first: 16_380, count: 8)
        var values: [UInt32] = []
        for index in 0..<slice.count { values.append(slice[index]) }
        #expect(values == (16_380..<16_388).map { UInt32($0) })
        let short = table.slice(first: 39_998, count: 100).count
        #expect(short == 2)
        let empty = table.slice(first: 50_000, count: 1).isEmpty
        #expect(empty)
    }

    @Test func endsWhatItHolds() throws {
        let ended = Ended()
        do {
            var table = try Table<Element>(capacity: 8000)
            for value in 0..<7000 { try table.append(Element(value: value, ended: ended)) }
            table[6999].value += 1
            #expect(table[6999].value == 7000)
            #expect(ended.count.load(ordering: .relaxed) == 0)
        }
        #expect(ended.count.load(ordering: .relaxed) == 7000)
    }

    @Test func takesBackTheLast() throws {
        var table = try Table<Int>(capacity: 2)
        try table.append(1)
        try table.append(2)
        let last = table.popLast()
        #expect(last == 2 && table.count == 1)
        try table.append(3)
        let back = [table.popLast(), table.popLast(), table.popLast()]
        #expect(back == [3, 1, nil])
    }

    @Test func noMemory() {
        // More pieces' pointers than one piece holds, an element larger than a piece, and a
        // capacity that no memory has room for.
        #expect(throws: Errno.ENOMEM) { _ = try Table<InlineArray<8192, UInt64>>(capacity: 8193) }
        #expect(throws: Errno.ENOMEM) { _ = try Table<InlineArray<8193, UInt64>>(capacity: 1) }
        #expect(throws: Errno.ENOMEM) { _ = try Table<Int>(capacity: .max) }
        #expect(throws: Errno.ENOMEM) { _ = try Table<Int>(capacity: -1) }
    }

    @Test func textOfTheSource() {
        let bytes = ("arm,pl011" as StaticString).bytes
        #expect(bytes.byteCount == 9)
        #expect(bytes.load(fromByteOffset: 0, as: UInt8.self) == 0x61)
    }
}
