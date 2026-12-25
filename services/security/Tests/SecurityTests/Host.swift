// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import KernelFoundation
import Security
import Synchronization

/// The memory that one test sees: how often it may still be asked for, and what it holds.
final class Memory: Sendable {
    let left: Atomic<Int>
    let held = Atomic<Int>(0)
    init(allocations: Int = .max) { left = Atomic(allocations) }
    @TaskLocal static var current: Memory?
}

// What the kernel supplies to the foundation, for the tests.
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    if let memory = Memory.current {
        if memory.left.wrappingSubtract(1, ordering: .relaxed).oldValue <= 0 { return nil }
        memory.held.wrappingAdd(1, ordering: .relaxed)
    }
    return UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ pointer: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    Memory.current?.held.wrappingSubtract(1, ordering: .relaxed)
    pointer.deallocate()
}
// Only a panic asks, and a test cannot make one: it would end the tests.
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}

/// A credential with these identities and nothing else.
func credential(
    user: UInt32 = 1000, group: UInt32 = 1000, realUser: UInt32 = 1000, realGroup: UInt32 = 1000,
    savedUser: UInt32 = 1000, savedGroup: UInt32 = 1000, capabilityMode: Bool = false
) -> Credential {
    Credential(
        user: user, group: group, realUser: realUser, realGroup: realGroup, savedUser: savedUser,
        savedGroup: savedGroup, isInCapabilityMode: capabilityMode)
}

func errno(_ body: () throws(Errno) -> Void) -> Errno? {
    do throws(Errno) {
        try body()
        return nil
    } catch {
        return error
    }
}

func supplementary(_ credential: borrowing Credential) -> [UInt32] {
    var list: [UInt32] = []
    for index in 0..<credential.supplementaryGroupCount { list.append(credential.supplementaryGroup(at: index)) }
    return list
}
