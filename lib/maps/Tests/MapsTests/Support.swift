// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Foundation
@testable import KernelFoundation
@testable import Maps

// What the kernel supplies to the foundation, for the tests.

/// The memory that maps take. All tests are in one serialized suite, so one is enough.
enum Heap {
    /// Allocations that succeed before one fails. Below zero: all do.
    nonisolated(unsafe) static var left = -1
    nonisolated(unsafe) static var live = 0
}

@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    if Heap.left == 0 { return nil }
    if Heap.left > 0 { Heap.left -= 1 }
    Heap.live += 1
    let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
    memory.initializeMemory(as: UInt8.self, repeating: 0xa5, count: size)
    return memory
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    Heap.live -= 1
    memory.initializeMemory(as: UInt8.self, repeating: 0xdb, count: size)
    memory.deallocate()
}
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    FileHandle.standardError.write(Data(bytes: bytes, count: count))
}
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
// A panic ends the process, so that an exit test sees it. It would spin for ever.
@_cdecl("panic_reported") func hostPanicReported() { exit(70) }
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}

/// How many entries are alive.
final class Tally {
    var live = 0
}

/// An entry as a program's map has them, in small. `offset` is that of its first page.
struct Piece: MapEntry, ~Copyable {
    var kind: UInt8
    var offset: UInt64
    var value: UInt8
    let tally: Tally

    init(kind: UInt8 = 0, offset: UInt64 = 0, value: UInt8 = 0, _ tally: Tally) {
        self.kind = kind
        self.offset = offset
        self.value = value
        self.tally = tally
        tally.live += 1
    }

    deinit { tally.live -= 1 }

    /// Kind 3 joins nothing, as a guard does not.
    static var alone: UInt8 { 3 }

    mutating func split(after pages: UInt64) -> Piece {
        Piece(kind: kind, offset: offset &+ pages, value: value, tally)
    }

    borrowing func continues(into next: borrowing Piece, after pages: UInt64) -> Bool {
        kind != Self.alone && next.kind == kind && next.value == value && next.offset == offset &+ pages
    }
}

/// A repeatable source of numbers.
struct Random: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
