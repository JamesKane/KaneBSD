// SPDX-License-Identifier: BSD-2-Clause
import CFoundation

// The foundation calls up for these.
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
/// For a test that refuses the allocations of its own run, as the nodes of a map.
enum HostMemoryFailure {
    @TaskLocal static var isRefused: (@Sendable () -> Bool)?
}

@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    if HostMemoryFailure.isRefused?() == true { return nil }
    return UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) { memory.deallocate() }
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}
