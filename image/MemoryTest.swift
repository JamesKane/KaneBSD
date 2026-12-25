// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation

// Frames and zones at every boot, on one CPU.

private func word(_ address: UInt64) -> UnsafeMutablePointer<UInt64> {
    // Sound: only of memory that this file allocated.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!
}

/// A page table's frames are zeroed, also when they were in use before.
private func testZeroed() -> Bool {
    do throws(Errno) {
        var first: UInt64 = 0
        do {
            let block = try allocateFrames(order: 1, .mapping)
            first = directMapped(block.first).rawValue
            for index in 0..<UInt64(1024) {
                // Sound: inside the block.
                unsafe word(first + index * 8).pointee = .max
            }
        }
        let table = try allocateFrames(order: 1, .pageTable)
        // The lists give the newest free block first.
        guard directMapped(table.first).rawValue == first else { return false }
        for index in 0..<UInt64(1024) {
            // Sound: the same.
            if unsafe word(first + index * 8).pointee != 0 { return false }
        }
        return true
    } catch {
        return false
    }
}

private func testFrames() -> Bool {
    let before = frameCounts()
    do throws(Errno) {
        for order in UInt8(0)...4 {
            let block = try allocateFrames(order: order, .mapping)
            guard block.first.isAligned(to: 4096 << UInt64(order)), frameState(block.first) == .kernel(.mapping) else {
                return false
            }
        }
        // More single frames than a cache holds, and a zeroed one.
        for _ in 0..<200 {
            let first = try allocateFrames(order: 0, .stack).leak()
            // Sound: leaked just above.
            _ = unsafe FrameBlock(adopting: first, order: 0)
        }
        let table = try allocateFrames(order: 1, .pageTable)
        guard frameState(table.first) == .kernel(.pageTable) else { return false }
    } catch {
        return false
    }
    let after = frameCounts()
    return after.total == before.total && before.free + before.cached == after.free + after.cached
}

private var itemLimit: Int { 256 }

/// What a test holds: addresses and sizes.
private struct Held {
    var addresses = InlineArray<256, UInt64>(repeating: 0)
    var sizes = InlineArray<256, Int>(repeating: 0)
    var isSound = true

    /// Marks the first and last word of a new item with its place.
    mutating func take(_ place: Int, _ size: Int) {
        // Sound: the alignment is a power of two. The memory is freed by `give`.
        guard let memory = unsafe memory_allocate(size, 8) else { return }
        let address = UInt64(UInt(bitPattern: memory))
        addresses[place] = address
        sizes[place] = size
        // Sound: an item of at least `size` bytes, aligned to 8, and the sizes are multiples of 8.
        unsafe word(address).pointee = UInt64(place)
        // Sound: the same.
        unsafe word(address + UInt64(size - 8)).pointee = UInt64(place)
    }

    mutating func give(_ place: Int) {
        let address = addresses[place], size = sizes[place]
        if address == 0 { return }
        // Sound: as in `take`.
        if unsafe word(address).pointee != UInt64(place) || word(address + UInt64(size - 8)).pointee != UInt64(place) {
            isSound = false
        }
        // Sound: from `memory_allocate` with this size, and not used again.
        unsafe memory_free(word(address), size, 8)
        addresses[place] = 0
    }
}

/// `count` items of `size` bytes, given back every third one first, so that they pass
/// through both magazines, the zone's lists and the slabs.
private func churn(_ held: inout Held, count: Int, size: Int) {
    for place in 0..<count { held.take(place, size) }
    for start in 0..<3 {
        for place in stride(from: start, to: count, by: 3) { held.give(place) }
    }
}

private func testItems() -> Bool {
    var held = Held()
    for _ in 0..<3 {
        churn(&held, count: itemLimit, size: 64)
        churn(&held, count: itemLimit, size: 512)
        churn(&held, count: 24, size: 4096)
        churn(&held, count: 3, size: 16384)
        churn(&held, count: 2, size: 65536)
    }
    var size = 16
    while size <= 3072 {
        churn(&held, count: 20, size: size)
        size += 200
    }
    return held.isSound
}

private func testZone(_ context: inout Sleepable) -> Bool {
    do throws(Errno) {
        let zone = try Zone(name: "test", size: 200, alignment: 64)
        var items = InlineArray<64, UInt64>(repeating: 0)
        for index in 0..<64 {
            // Sound: freed below, once.
            guard let item = unsafe zone.allocate() else { return false }
            items[index] = UInt64(UInt(bitPattern: item))
            if items[index] & 63 != 0 { return false }
        }
        for index in 0..<64 {
            // Sound: from the zone, and not used again.
            unsafe zone.free(word(items[index]))
        }
        // The first try is refused.
        failAllocations(1)
        let item = unsafe allocateWaiting(zone, &context)
        let refused = refusedAllocations()
        failAllocations(0)
        // Sound: from the zone, and not used again.
        unsafe zone.free(item)
        let counts = zone.counts()
        return refused == 1 && counts.allocations == 65 && counts.frees == 65 && counts.failures == 1
    } catch {
        return false
    }
}

/// A run that may be refused anything, and must leave nothing behind.
private func refusable() -> Bool {
    var held = Held()
    for place in 0..<40 { held.take(place, place < 36 ? 96 : 8192) }
    for place in 0..<40 { held.give(place) }
    do throws(Errno) {
        _ = try allocateFrames(order: 0, .mapping)
        _ = try allocateFrames(order: 3, .mapping)
    } catch {
        guard error == .ENOMEM else { return false }
    }
    return held.isSound
}

private func testFailures(_ loader: borrowing LoaderMetadata) -> Bool {
    var number: UInt64 = 0
    var refused: UInt64 = 0
    repeat {
        number += 1
        failAllocations(number)
        guard refusable() else { return false }
        refused = refusedAllocations()
    } while refused != 0 && number < 10_000
    failAllocations(3, every: true)
    let every = refusable() && refusedAllocations() > 0
    failAllocations(0)
    // What loader.conf asks for.
    failAllocations(asSetIn: loader)
    let asked = refusable()
    failAllocations(0)
    return every && asked && refused == 0 && number > 40
}

/// Frames that neither the lists, the caches nor the slabs have.
func outstandingFrames() -> UInt64 {
    var slabs: UInt64 = 0
    forEachZone { _, _, frames in slabs += frames }
    let counts = frameCounts()
    return counts.total - counts.free - counts.cached - slabs
}

private func testCounters() -> Bool {
    var agree = true
    forEachZone { _, counts, _ in
        if counts.used != counts.cached + counts.allocations - counts.frees { agree = false }
    }
    return agree
}

/// The records say the same as the lists, the caches and the zones.
private func testRecords(_ ram: borrowing MemoryRuns, held: UInt64) -> Bool {
    var free: UInt64 = 0, cached: UInt64 = 0, slab: UInt64 = 0, kernel: UInt64 = 0
    // A free block may go on into the next run.
    var next: UInt64 = 0
    for index in 0..<ram.count {
        next = max(next, ram[index].start.rawValue)
        while next < ram[index].end {
            var step: UInt64 = 1
            switch frameState(Address(next)) {
            case .absent: return false
            case .reserved: if ram[index].isUsable { return false }
            case .free(let order):
                // A frame inside a block is passed with its block, so none is met here.
                guard order <= FrameBlock.largestOrder else { return false }
                step = 1 << UInt64(order)
                free += step
            case .kernel(.cached): cached += 1
            case .kernel, .object: kernel += 1
            case .slab: slab += 1
            }
            next += step * 4096
        }
    }
    var frames: UInt64 = 0
    forEachZone { _, _, zoneFrames in frames += zoneFrames }
    let counts = frameCounts()
    return free == counts.free && cached == counts.cached && slab == frames && kernel == held
}

/// `ram` is what the allocator was started with.
func testMemory(_ ram: borrowing MemoryRuns, _ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
    let held = outstandingFrames()
    report("frames", testFrames())
    report("zeroed frames", testZeroed())
    report("items", testItems())
    report("zone", testZone(&context))
    report("allocation failures", testFailures(loader))
    report("zone counters", testCounters())
    report("no frame lost", outstandingFrames() == held && testRecords(ram, held: held))
}
