// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// Each of the foundation's shapes, used once in the kernel at every boot. Here until M1 has
// a place for self-tests.

private struct Table: ~Copyable { var sum: UInt64 = 40 }
private let table = Late<SpinLock<Table>>()
private let destroyed = Atomic<UInt64>(0)

private struct Shared: Counted, ~Copyable {
    let references = RefCount()
    let number: UInt64
    deinit { destroyed.wrappingAdd(number, ordering: .relaxed) }
}

/// The shape of every method table (docs/lld/foundation.md): a protocol, a table made from a
/// type that conforms, and a context word.
private protocol Source: ~Copyable {
    func read(into bytes: inout MutableSpan<UInt8>, _ context: inout Sleepable) throws(Errno) -> Int
}

private struct SourceMethods {
    private let read: (UInt, inout MutableSpan<UInt8>, inout Sleepable) throws(Errno) -> Int

    @inline(__always) init<T: Source & ~Copyable>(_: T.Type) {
        read = { (object, bytes, context) throws(Errno) in
            // Sound: whoever pairs a table with an object vouches for its type.
            try unsafe UnsafePointer<T>(bitPattern: object)!.pointee.read(into: &bytes, &context)
        }
    }

    /// `object` is the address of a value of the type the table was made from.
    @unsafe func read(_ object: UInt, into bytes: inout MutableSpan<UInt8>, _ context: inout Sleepable) throws(Errno) -> Int {
        try read(object, &bytes, &context)
    }
}

private struct Pattern: Source, ~Copyable {
    let byte: UInt8
    func read(into bytes: inout MutableSpan<UInt8>, _ context: inout Sleepable) throws(Errno) -> Int {
        if bytes.count > 4 { throw .EINVAL }
        for index in bytes.indices { bytes[index] = byte }
        return bytes.count
    }
}

@inline(never) private func callThrough(_ methods: borrowing SourceMethods, _ object: UInt, count: Int, _ context: inout Sleepable) -> Int {
    var bytes = InlineArray<8, UInt8>(repeating: 0)
    var all = bytes.mutableSpan
    var part = all._mutatingExtracting(first: count)
    do throws(Errno) {
        // Sound: `testMethods` passes the address of a Pattern, and a Pattern's table.
        let read = try unsafe methods.read(object, into: &part, &context)
        return read + Int(part[count - 1])
    } catch {
        return -Int(error.rawValue)
    }
}

private func testLock(_ context: inout Sleepable) -> Bool {
    do throws(Errno) { try table.start(SpinLock(Table())) } catch { return false }
    do throws(Errno) { try table.start(SpinLock(Table())); return false } catch { guard error == .EBUSY else { return false } }
    table.value.withLock(&context) { table, _ in table.sum += 1 }
    return table.value.withLock(&context) { table, _ in table.sum += 1; return table.sum } == 42
}

private func testInterrupts(_ context: inout Sleepable) -> Bool {
    let before = interrupts_masked()
    let inside = table.value.withLock(&context) { _, _ in interrupts_masked() }
    guard inside, interrupts_masked() == before else { return false }
    #if arch(riscv64)
    // Only here can interrupts be unmasked with nothing to take them: `sie` turns off each
    // kind by itself. The other ports wait for M1's vectors.
    riscv_disable_each_interrupt()
    interrupts_restore(2)
    let masked = table.value.withLock(&context) { _, _ in interrupts_masked() }
    let after = interrupts_masked()
    _ = interrupts_mask()
    return masked && !after
    #else
    return true
    #endif
}

private func testReferences() -> Bool {
    do {
        guard let first = Ref(Shared(number: 7)) else { return false }
        let second = first.share()
        _ = consume first
        guard destroyed.load(ordering: .relaxed) == 0, second.object.number == 7 else { return false }
    }
    return destroyed.load(ordering: .relaxed) == 7
}

private func testMethods(_ context: inout Sleepable) -> Bool {
    let pattern = Pattern(byte: 9)
    let methods = SourceMethods(Pattern.self)
    return withUnsafePointer(to: pattern) { object in
        let address = UInt(bitPattern: object)
        return callThrough(methods, address, count: 3, &context) == 12
            && callThrough(methods, address, count: 5, &context) == -22
    }
}

func testFoundation(_ context: inout Sleepable) {
    func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
    report("lock", testLock(&context))
    report("interrupts", testInterrupts(&context))
    report("references", testReferences())
    report("methods", testMethods(&context))
}
