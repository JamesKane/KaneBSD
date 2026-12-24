// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The message buffer's ring and the walk behind a panic's backtrace, at every boot.

/// Whether the newest text in the ring is `expected`.
private func holds(_ ring: MessageRing, _ written: borrowing Atomic<Int>, _ expected: StaticString) -> Bool {
    var bytes = InlineArray<32, UInt8>(repeating: 0)
    var span = bytes.mutableSpan
    guard ring.read(into: &span, written) == expected.utf8CodeUnitCount else { return false }
    for index in 0..<expected.utf8CodeUnitCount {
        // Sound: a StaticString's pointer is to that many bytes.
        if unsafe bytes[index] != expected.utf8Start[index] { return false }
    }
    return true
}

private func append(_ ring: MessageRing, _ written: borrowing Atomic<Int>, _ text: StaticString) {
    // Sound: a StaticString's pointer is to that many bytes, which are never freed.
    ring.append(unsafe Span(_unsafeStart: text.utf8Start, count: text.utf8CodeUnitCount), written)
}

private func testRing() -> Bool {
    // Eight bytes of ring, and eight after it that must stay as they are.
    var memory = InlineArray<16, UInt8>(repeating: 0x2e)
    let written = Atomic<Int>(0)
    let passed = withUnsafeMutablePointer(to: &memory) { memory in
        // Sound: the memory outlives the ring, which uses its first eight bytes.
        let ring = unsafe MessageRing(start: UnsafeMutableRawPointer(memory).assumingMemoryBound(to: UInt8.self), capacity: 8)
        guard holds(ring, written, "") else { return false }
        append(ring, written, "abcde")
        guard holds(ring, written, "abcde") else { return false }
        // Over the end.
        append(ring, written, "fghij")
        guard holds(ring, written, "cdefghij") else { return false }
        // Longer than the ring.
        append(ring, written, "klmnopqrstuvwxyz0123")
        guard holds(ring, written, "wxyz0123") else { return false }
        append(ring, written, "45")
        return holds(ring, written, "yz012345")
    }
    for index in 8..<16 where memory[index] != 0x2e { return false }
    return passed
}

/// The console's own buffer: a line that was logged is its newest text, cut as on the console.
private func testMessages() -> Bool {
    let digits: StaticString = "0123456789012345678901234567890123456789"
    // More than a line holds.
    log("  cut: \(digits)\(digits)\(digits)012345678901234567890123456789")
    var bytes = InlineArray<122, UInt8>(repeating: 0)
    var span = bytes.mutableSpan
    guard Console.readMessages(into: &span) == 122 else { return false }
    // The end of the line before, then 117 bytes of this one, "…" and the line end.
    return bytes[0] == 0x0a && bytes[1] == 0x20 && bytes[117] == 0x39 && bytes[118] == 0xe2
        && bytes[121] == 0x0a
}

/// What a chain of three calls saw: where each returns to, and what the walk found.
private struct Chain {
    var expected = InlineArray<3, UInt64>(repeating: 0)
    var found = InlineArray<3, UInt64>(repeating: 0)
    var count = 0
}

// Each call is followed by work that stays, or it would become a jump, with no frame left.
private let returned = Atomic<Int>(0)

@inline(never) private func inner(_ chain: inout Chain) {
    chain.expected[0] = cpu_return_address()
    let frame = processor_frame()
    // Sound: `stack_of` returns only memory that is a stack.
    unsafe Backtrace.walk(from: frame, in: stack_of(frame)) { address in
        if chain.count < 3 { chain.found[chain.count] = address }
        chain.count += 1
    }
}

@inline(never) private func middle(_ chain: inout Chain) {
    chain.expected[1] = cpu_return_address()
    inner(&chain)
    returned.wrappingAdd(1, ordering: .relaxed)
}

@inline(never) private func outer(_ chain: inout Chain) {
    chain.expected[2] = cpu_return_address()
    middle(&chain)
    returned.wrappingAdd(1, ordering: .relaxed)
}

private func testBacktrace() -> Bool {
    var chain = Chain()
    outer(&chain)
    // Beyond the three are this function's caller and those above it.
    guard chain.count > 3 else { return false }
    for index in 0..<3 where chain.found[index] != chain.expected[index] { return false }
    return true
}

/// Frames that are damaged end the walk. Here "the stack" is a small array.
private func testDamagedFrames() -> Bool {
    var words = InlineArray<8, UInt64>(repeating: 0)
    return withUnsafeMutablePointer(to: &words) { pointer in
        let low = UInt64(UInt(bitPattern: pointer))
        let stack = memory_range(low: low, high: low + 64)
        // Sound: the array is eight words.
        let word = unsafe UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: UInt64.self)
        #if arch(riscv64)
        let above: UInt64 = 16
        #else
        let above: UInt64 = 0
        #endif
        func count(from frame: UInt64) -> Int {
            var count = 0
            // Sound: the range is the array.
            unsafe Backtrace.walk(from: frame, in: stack) { _ in count += 1 }
            return count
        }
        // Two records: at words 2 and 4. The second links back to the first.
        unsafe word[2] = low + 32 + above
        unsafe word[3] = 1
        unsafe word[4] = low + 16 + above
        unsafe word[5] = 2
        let first = low + 16 + above
        return count(from: first) == 2  // not increasing
            && count(from: first + 1) == 0  // misaligned
            && count(from: 0) == 0
            && count(from: low &- 64) == 0  // below the stack
            && count(from: low + 64 + above) == 0  // above it
    }
}

func testConsole() {
    func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
    report("ring", testRing())
    report("messages", testMessages())
    report("backtrace", testBacktrace())
    report("damaged frames", testDamagedFrames())
}
