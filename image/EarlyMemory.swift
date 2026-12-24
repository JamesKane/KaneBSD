// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

/// A small area that serves requests for memory until M1 has the kernel's zones. Memory
/// that is given back is not used again.
nonisolated(unsafe) private var area = InlineArray<2048, UInt64>(repeating: 0)
private let used = Atomic<Int>(0)

@c @implementation
public func memory_allocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    guard size > 0, alignment > 0, alignment <= 16, size <= 2048 * 8 else { return nil }
    let taken = (size + 15) & ~15
    // Relaxed: the number only divides the area. Whoever shares the memory orders its contents.
    let end = used.wrappingAdd(taken, ordering: .relaxed).newValue
    guard end <= 2047 * 8 else { return nil }
    // Sound: `area` is a global, so its address stays, and no other caller gets this part of it.
    let base = withUnsafeMutablePointer(to: &area) { UnsafeMutableRawPointer($0) }
    return unsafe (base + 15).alignedDown(toMultipleOf: 16) + (end - taken)
}

@c @implementation
public func memory_free(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {}
