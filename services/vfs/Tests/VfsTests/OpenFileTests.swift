// SPDX-License-Identifier: BSD-2-Clause
//
// The slots of a descriptor table and the bytes of a pipe's ring, against plain models. The
// places of a pipe and of a range lock need a world, so check/Models runs those.
import CFoundation
import KernelFoundation
import Testing
@testable import Vfs

@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}

/// The number of the allocation that is refused, counted from 1 in the run that sets it.
final class Refusals: @unchecked Sendable {
    @TaskLocal static var current: Refusals?
    let which: Int
    var asked = 0
    init(_ which: Int) { self.which = which }
}

@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    if let refusals = Refusals.current {
        refusals.asked += 1
        if refusals.asked == refusals.which { return nil }
    }
    return UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) { memory.deallocate() }
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}

struct Random {
    var state: UInt64
    mutating func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(bound))
    }
}

/// Grows the table so that `index` is in it, as a descriptor table does. False: no memory.
private func grow(_ table: inout SlotTable<Int>, to index: Int, limit: Int) -> Bool {
    if index < table.capacity { return true }
    do throws(Errno) {
        let room = try SlotTable<Int>.room(table.grown(toHold: index, limit: limit))
        _ = table.adopt(room)
        return true
    } catch {
        return false
    }
}

/// Random operations with the allocation of the given number refused. Returns how many were
/// asked for.
private func runSlots(seed: UInt64, refused: Int) throws -> Int {
    let refusals = Refusals(refused)
    try Refusals.$current.withValue(refusals) {
        var random = Random(state: seed)
        var table = try SlotTable<Int>()
        var model: [Int: Int] = [:]
        let limit = 200
        for step in 0..<4000 {
            let index = random.next(limit)
            switch random.next(6) {
            case 0, 1:
                // The lowest from a number on, which is what `dup` and `open` take.
                let minimum = random.next(2) == 0 ? 0 : index
                var free = minimum
                while model[free] != nil { free += 1 }
                #expect(table.lowestFree(from: minimum) == free)
                if free < limit, grow(&table, to: free, limit: limit) {
                    #expect(table.put(step, at: free) == nil)
                    model[free] = step
                }
            case 2:
                if grow(&table, to: index, limit: limit) {
                    let old = table.put(step, at: index)
                    #expect(old == model[index])
                    model[index] = step
                }
            case 3, 4:
                let taken = table.take(index)
                #expect(taken == model[index])
                model[index] = nil
            default:
                let next = model.keys.filter { $0 >= index }.min()
                #expect(table.nextTaken(from: index) == next)
                let read = table.with(index) { $0 }
                #expect(read == model[index])
                let changed: Void? = table.change(index) { $0 += 1 }
                #expect((changed != nil) == (model[index] != nil))
                if model[index] != nil { model[index]! += 1 }
            }
            #expect(table.isTaken(index) == (model[index] != nil))
        }
    }
    return refusals.asked
}

@Test func slotsAgainstAModel() throws {
    for seed: UInt64 in 1...20 {
        let asked = try runSlots(seed: seed, refused: 0)
        // Then each allocation of the same run refused in turn: nothing is lost by it.
        for which in 1...max(asked, 1) { _ = try runSlots(seed: seed, refused: which) }
    }
}

@Test func ringAgainstAModel() throws {
    var ring = try PipeRing(pages: 16)
    var random = Random(state: 7)
    let capacity = ring.capacity
    var model = [UInt8](repeating: 0, count: capacity)
    for step in 0..<4000 {
        var position = random.next(capacity)
        var left = 1 + random.next(10000)
        let isWrite = random.next(2) == 0
        while left > 0 {
            let done = ring.withRun(position, left) { bytes in
                let count = bytes.byteCount
                for index in 0..<count {
                    let at = (position + index) % capacity
                    if isWrite {
                        let byte = UInt8(truncatingIfNeeded: step &+ at)
                        bytes.storeBytes(of: byte, toByteOffset: index, as: UInt8.self)
                        model[at] = byte
                    } else {
                        #expect(bytes.unsafeLoad(fromByteOffset: index, as: UInt8.self) == model[at])
                    }
                }
                return count
            }
            // A run ends only at a page's end.
            #expect(done == min(left, PipeRing.pageBytes - position % PipeRing.pageBytes))
            left -= done
            position += done
        }
    }
}

@Test func ringWithoutMemory() {
    for which in 1...18 {
        Refusals.$current.withValue(Refusals(which)) {
            do throws(Errno) { _ = try PipeRing(pages: 16) } catch { #expect(error == .ENOMEM) }
        }
    }
}
