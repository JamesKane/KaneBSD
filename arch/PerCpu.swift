// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import KernelFoundation

/// This CPU's number. The context proves that the thread stays on it while the number is used.
@inline(__always) public func cpuId<C: StaysPut & ~Copyable>(_ context: inout C) -> UInt32 { percpu_id() }

/// The number of the CPU this ran on. It may be another one by the time the caller looks.
@inline(__always) public func cpuHint() -> UInt32 { percpu_id() }

/// Nil until the boot code is a thread.
@inline(__always) public func currentThread() -> UnsafeMutableRawPointer? {
    // Sound: only the address is read. Whoever follows it vouches for the thread.
    unsafe percpu_thread()
}

/// Just before `context_switch`, with interrupts masked. `stackTop` is the end of the stack.
/// Traps from programs start 16 bytes below it: the top word is where the switch keeps the
/// stack pointer.
@inline(__always) public func setCurrentThread<C: StaysPut & ~Copyable>(
    _ thread: UnsafeMutableRawPointer, stackTop: Address<KernelVirtual>, _ context: inout C
) {
    // Sound: only stored. On amd64 the CPU's area names its own TSS, which stays.
    unsafe percpu_set_thread(thread, stackTop.rawValue - 16)
}
