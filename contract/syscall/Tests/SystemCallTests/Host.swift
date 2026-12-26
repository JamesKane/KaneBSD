// SPDX-License-Identifier: BSD-2-Clause
import CFoundation

// What the kernel supplies to the modules below, for the tests. None of these tests allocates
// or panics.

@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ pointer: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    pointer.deallocate()
}
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}
