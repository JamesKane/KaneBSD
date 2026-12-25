// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Foundation

// What the kernel supplies to the foundation, for the tests. The parser takes no memory.

@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? { nil }
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {}
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    FileHandle.standardError.write(Data(bytes: bytes, count: count))
}
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
// A panic ends the process, so that an exit test sees it. It would spin for ever.
@_cdecl("panic_reported") func hostPanicReported() { exit(70) }
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}
