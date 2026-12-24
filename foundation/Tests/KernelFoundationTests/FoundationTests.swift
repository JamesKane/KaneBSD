// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Foundation
import Synchronization
import Testing
@testable import KernelFoundation

// What the kernel supplies to this module, for the tests.
private let console = Mutex<[String]>([])
private let live = Atomic<Int>(0)

@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    let line = String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self)
    console.withLock { $0.append(line) }
}
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    if size > 1 << 20 { return nil }
    live.wrappingAdd(1, ordering: .relaxed)
    return UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    live.wrappingSubtract(1, ordering: .relaxed)
    memory.deallocate()
}
// Only a panic asks, and a test cannot make one: it would end the tests.
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}

@Suite struct ThenMaskedTests {
    /// The second closure sees the result, and the lock is free by then.
    @Test func runsAfterTheRelease() {
        let lock = SpinLock(1)
        var context = Sleepable()
        var seen = 0
        let result = lock.withLock(&context, thenMasked: { (result: borrowing Int, masked) in
            let value = lock.withLock(&masked) { value, _ in value += 1; return value }
            seen = value * 10 + result
        }) { value, _ in value += 1; return value }
        #expect(result == 2 && seen == 32)
    }
}

private struct Pair: ~Copyable { var a = 0, b = 0 }
private let shared = Late<SpinLock<Pair>>()

private final class Tally: Sendable { let count = Atomic<Int>(0) }
private struct Object: Counted, ~Copyable {
    let references = RefCount()
    let tally: Tally
    deinit { tally.count.wrappingAdd(1, ordering: .relaxed) }
}
private struct Large: Counted, ~Copyable {
    let references = RefCount()
    let bytes = InlineArray<2_000_000, UInt8>(repeating: 0)
}

private func text(_ message: Message) -> String {
    var line = message.line
    line.end()
    return String(decoding: (0..<line.count).map { line.bytes[$0] }, as: UTF8.self)
}

@Suite(.serialized) struct Sharing {
    @Test func lockUnderThreads() throws {
        try shared.start(SpinLock(Pair()))
        #expect(throws: Errno.EBUSY) { try shared.start(SpinLock(Pair())) }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            var context = Sleepable()
            for _ in 0..<200_000 { shared.value.withLock(&context) { pair, _ in pair.a += 1; pair.b += 2 } }
        }
        var context = Sleepable()
        #expect(shared.value.withLock(&context) { pair, _ in pair.a == 1_600_000 && pair.b == 3_200_000 })
    }

    @Test func lockIsReleasedByAnError() {
        let lock = SpinLock(1)
        var context = Sleepable()
        #expect(throws: Errno.EIO) { try lock.withLock(&context) { (_, _) throws(Errno) in throw .EIO } }
        #expect(lock.withLock(&context) { value, _ in value } == 1)
    }

    @Test func referencesUnderThreads() throws {
        let before = live.load(ordering: .relaxed)
        let tally = Tally()
        do {
            let first = try Holder(tally: tally)
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                for _ in 0..<100_000 { let another = first.reference.share(); _ = another.object.tally }
            }
            #expect(tally.count.load(ordering: .relaxed) == 0)
        }
        #expect(tally.count.load(ordering: .relaxed) == 1)
        #expect(live.load(ordering: .relaxed) == before)
    }

    private final class Holder: Sendable {
        let reference: Ref<Object>
        init(tally: Tally) throws {
            guard let reference = Ref(Object(tally: tally)) else { throw Errno.ENOMEM }
            self.reference = reference
        }
    }

    @Test func noMemory() {
        let reference = Ref(Large())
        let isNil = reference == nil
        #expect(isNil)
    }
}

@Suite struct Counting {
    @Test func lastReleaseIsKnown() {
        let count = RefCount()
        count.acquire()
        let first = count.release(), second = count.release()
        #expect(!first && second)
    }

    @Test func overflowSticks() {
        let count = RefCount(startingAt: 1 << 31)
        count.acquire()
        let after = count.value, isLast = count.release(), last = count.value
        #expect(after == 3 << 30 && !isLast && last == 3 << 30)
    }

    @Test func releasedTooOften() {
        let count = RefCount(startingAt: 0)
        let isLast = count.release(), after = count.value
        #expect(!isLast && after == 3 << 30)
    }
}

@Suite struct Values {
    @Test func addresses() {
        let page = Address<Physical>(0x1000)
        #expect((page + 0x234).rawValue == 0x1234)
        #expect(page.advanced(by: .max) == nil && page.advanced(by: 1)?.rawValue == 0x1001)
        #expect((page + 16).distance(from: page) == 16 && page.distance(from: page + 16) == nil)
        #expect(page.isAligned(to: 4096) && !(page + 8).isAligned(to: 16))
        #expect((page + 0xfff).roundedDown(to: 4096) == page)
    }

    private struct Rights: BitFlags {
        let rawValue: UInt8
        static let read = Rights(rawValue: 1), write = Rights(rawValue: 2)
    }

    @Test func flags() {
        let both = Rights.read | .write
        #expect(both.contains(.read) && both.contains(both) && !Rights.read.contains(both))
        #expect(both & .write == .write && Rights.read & .write == .none)
    }

    @Test func errors() {
        #expect(Errno.ENOMEM.rawValue == 12 && Errno.EWOULDBLOCK == .EAGAIN && Errno.ENOTCAPABLE.name.description == "ENOTCAPABLE")
        #expect(Errno(rawValue: 0) == nil && Errno(rawValue: -1) == nil)
    }
}

@Suite struct Text {
    @Test func numbers() {
        #expect(text("\(0) \(-7) \(UInt64.max) \(Int64.min) \(Int8(-128))") == "0 -7 18446744073709551615 -9223372036854775808 -128\n")
        #expect(text("\(hex: 0) \(hex: 0xdeadbeef) \(hex: UInt64.max) \(hex: Int8(-1))") == "0x0 0xdeadbeef 0xffffffffffffffff 0xff\n")
    }

    @Test func parts() {
        #expect(text("plain") == "plain\n")
        #expect(text("nvme\(0): \(Errno.EIO) at \(Address<Bus>(4096))") == "nvme0: EIO at 0x1000\n")
        let outside: [UInt8] = [0x61, 0x1b, 0x5b, 0x0a, 0x80, 0x62]
        #expect(text("<\(outside.span)>") == "<a?[??b>\n")
    }

    @Test func longLines() {
        let full = [UInt8](repeating: 0x78, count: 120)
        #expect(text("\(full.span)") == String(repeating: "x", count: 120) + "\n")
        #expect(text("\(full.span)y") == String(repeating: "x", count: 117) + "…\n")
        // The cut would fall inside the "é", so all of it goes.
        #expect(text("\(full.span.extracting(first: 116))éabcdef") == String(repeating: "x", count: 116) + "…\n")
    }

    @Test func logWritesWholeLines() {
        log("one \(1)")
        #expect(console.withLock { $0.contains("one 1\n") })
    }
}
