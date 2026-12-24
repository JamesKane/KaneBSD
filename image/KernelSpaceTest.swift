// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Synchronization

// The final table, mappings and stacks, at every boot. Each port's test has the two ways to
// reach an address that may fault: `readFaults`, which takes the fault by .fixups, and
// `traps`, which expects the trap.

/// Something in writable data.
private let marker = Atomic<UInt64>(0x1234_5678)

private func load(_ address: UInt64) -> UInt64 {
    // Sound: the test passes addresses that are mapped.
    unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
}

private func store(_ address: UInt64, _ value: UInt64) {
    // Sound: the test passes addresses of its own mappings.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private func testProtections(_ imagePhysical: Address<Physical>) -> Bool {
    let image = KernelImage.current
    let text = imagePhysical.rawValue + (image.textStart - image.start)
    var passed = true
    // Code and read-only data, and what the direct map shows of the same memory.
    let readOnly: InlineArray<4, UInt64> = [
        image.textStart, image.start,
        directMapped(Address(text)).rawValue, directMapped(imagePhysical).rawValue,
    ]
    for index in 0..<4 {
        if readFaults(readOnly[index]) || !traps(.write, readOnly[index]) { passed = false }
    }
    // The direct map runs nothing, and writable data is not run by any address.
    if !traps(.execute, directMapped(Address(text)).rawValue) { passed = false }
    withUnsafePointer(to: marker) { pointer in
        let address = UInt64(UInt(bitPattern: pointer))
        if !traps(.execute, address) { passed = false }
    }
    return passed
}

private func testBootGuards() -> Bool {
    var passed = true
    forEachBootGuard { start in
        if !readFaults(start) || !readFaults(start + StackSlot.stackSize - 8) { passed = false }
    }
    return passed
}

private func testMappings(_ context: inout Sleepable) throws(Errno) -> Bool {
    var passed = true
    let first = try Mapping.memory(pages: 3, &context)
    let second = try Mapping.memory(pages: 40, &context)
    let low = first.start.rawValue, high = second.start.rawValue
    for page in 0..<3 as Range<UInt64> { store(low + 4096 * page, 100 + page) }
    for page in 0..<40 as Range<UInt64> { store(high + 4096 * page, 200 + page) }
    for page in 0..<3 as Range<UInt64> where load(low + 4096 * page) != 100 + page { passed = false }
    for page in 0..<40 as Range<UInt64> where load(high + 4096 * page) != 200 + page { passed = false }
    // The page after each, and data that must not run.
    if !readFaults(low + 3 * 4096) || !traps(.read, high + 40 * 4096) || !traps(.execute, low) { passed = false }
    first.end(&context)
    second.end(&context)
    if !traps(.read, low) || !traps(.write, high) || !readFaults(high + 39 * 4096) { passed = false }

    let held = outstandingFrames()
    for round in 0..<600 as Range<UInt64> {
        let mapping = try Mapping.memory(pages: 7, &context)
        let address = mapping.start.rawValue
        store(address + 6 * 4096, round)
        if load(address + 6 * 4096) != round { passed = false }
        mapping.end(&context)
        if !readFaults(address + 6 * 4096) { passed = false }
    }
    // The 30th frame is refused: what it had taken goes back.
    failAllocations(30)
    do throws(Errno) {
        try Mapping.memory(pages: 40, &context).leak()
        passed = false
    } catch {
        if error != .ENOMEM { passed = false }
    }
    failAllocations(0)
    if outstandingFrames() != held { passed = false }
    let after = try Mapping.memory(pages: 7, &context)
    store(after.start.rawValue, 1)
    after.end(&context)
    return passed
}

/// RAM is never mapped as a device, whatever the memory type.
private func testDeviceMappings(_ context: inout Sleepable) throws(Errno) -> Bool {
    let memory = try Mapping.memory(pages: 2, &context)
    guard let found = KernelSpace.walker.lookUp(memory.start.rawValue + 4096 + 8, in: KernelTables()) else { return false }
    var passed = true
    let types: InlineArray<2, MemoryType> = [.normal, .device]
    for index in 0..<2 {
        do throws(Errno) {
            try Mapping.device(PhysicalRange(base: found.physical, size: 8), types[index], &context).leak()
            passed = false
        } catch {
            if error != .EINVAL { passed = false }
        }
    }
    // The table's address is the frame that the records say it is.
    let frame = found.physical.roundedDown(to: 4096)
    if frameState(frame) != .kernel(.mapping) { passed = false }
    memory.end(&context)
    if frameState(frame) != .kernel(.cached) { passed = false }
    return passed
}

private func testStacks(_ context: inout Sleepable) throws(Errno) -> Bool {
    var passed = true
    var tops = InlineArray<9, UInt64>(repeating: 0)
    for index in 0..<9 {
        let top = try Stack.make(&context).leak().rawValue
        tops[index] = top
        store(top - 8, UInt64(index))
        store(top - StackSlot.stackSize, UInt64(index))
        if top & (StackSlot.size - 1) != 0 { passed = false }
        if !readFaults(top - StackSlot.stackSize - 8) || !readFaults(top - StackSlot.size) { passed = false }
    }
    if !traps(.write, tops[0] - StackSlot.stackSize - 8) { passed = false }
    for index in 0..<9 where load(tops[index] - 8) != UInt64(index) { passed = false }
    // Eight are kept, still mapped, and the ninth is unmapped.
    // Sound: the tops of the stacks above, each once.
    for index in 0..<9 { unsafe Stack(adopting: Address(tops[index])).end(&context) }
    for index in 0..<8 where readFaults(tops[index] - 8) { passed = false }
    if !readFaults(tops[8] - 8) { passed = false }
    let again = try Stack.make(&context)
    if again.top.rawValue != tops[7] { passed = false }
    again.end(&context)
    return passed
}

enum TestAccess { case read, write, execute }

func testKernelSpace(_ imagePhysical: Address<Physical>, _ context: inout Sleepable) {
    report("kernel protections", testProtections(imagePhysical))
    report("boot guards", testBootGuards())
    do throws(Errno) {
        report("mappings", try testMappings(&context))
        report("device mappings", try testDeviceMappings(&context))
        report("stacks", try testStacks(&context))
    } catch {
        log("  error \(error.rawValue)")
        report("mappings", false)
    }
}
