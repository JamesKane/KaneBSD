// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// What `core` needs of an ISA to build the final table and the start table, and to shoot
// down, so that it need not ask which ISA it is.

/// The image's three segments, as linked addresses. Each starts on a page of its own:
/// read-only data, code, and writable data with .bss.
public struct KernelImage: Sendable {
    public let start: UInt64
    public let textStart: UInt64
    public let dataStart: UInt64
    public let end: UInt64

    public static var current: KernelImage {
        KernelImage(start: kernel_image_start(), textStart: kernel_image_text(), dataStart: kernel_image_data(),
                    end: kernel_image_limit())
    }
}

/// The lowest address of each guard, of `StackSlot.stackSize` bytes, below a stack of the
/// boot's or an area of CPU 0's.
public func forEachBootGuard(_ body: (UInt64) -> Void) {
    #if arch(x86_64)
    body(boot_stack_low() - StackSlot.stackSize)
    for number: UInt32 in 0..<4 { body(amd64_emergency_top(number) - StackSlot.size) }
    #elseif arch(arm64)
    for index: UInt64 in 0..<3 { body(arm64_boot_guard(index)) }
    #elseif arch(riscv64)
    body(boot_stack_low() - StackSlot.stackSize)
    body(riscv_emergency_stack_low() - StackSlot.stackSize)
    #endif
}

/// The registers that the early console is reached through by an address. Nil where it is
/// reached without one.
public var earlyConsoleRegisters: Address<Physical>? {
    #if arch(arm64)
    earlyConsolePhysical
    #else
    nil
    #endif
}

/// Whether the start table has one root for both halves, so that it copies the entries of
/// the kernel's half. arm64 has a root for each.
public var startTableSharesKernelRoot: Bool {
    #if arch(arm64)
    false
    #else
    true
    #endif
}

/// The start page in memory, and where the start table's root must be, if anywhere in
/// particular. `imageOffset` is what a linked address is above its physical one, and
/// `lowPages` two pages of RAM below 1 MiB, one to one in the boot table: amd64 needs them.
public func startTablePlaces(imageOffset: UInt64, lowPages: Address<Physical>?)
    -> (page: Address<Physical>, root: Address<Physical>?) {
    #if arch(x86_64)
    guard let lowPages else { panic("no pages below 1 MiB to start CPUs with") }
    return (lowPages, Address(lowPages.rawValue + 4096))
    #elseif arch(arm64)
    return (Address(startPage() &- imageOffset), nil)
    #elseif arch(riscv64)
    return (Address(startPageAddress.rawValue &- imageOffset), nil)
    #endif
}

/// Tells the start code about its table, which is complete. `writable` is where the start
/// page can be written now, before the change to the final table.
@unsafe public func useStartTable(root: Address<Physical>, kernelRoot: Address<Physical>, page: Address<Physical>,
                                  writable: UnsafeMutableRawPointer) throws(Errno) {
    #if arch(x86_64)
    // Sound: the caller's promise.
    try unsafe installStartCode(on: page, at: writable, root: root)
    #elseif arch(arm64)
    setStartRoots(userHalf: root, kernelHalf: kernelRoot)
    #elseif arch(riscv64)
    // Sound: the caller's promise.
    unsafe setStartTable(root: root, startPage: page)
    #endif
}

/// Sequentially consistent, also for the table walkers of this CPU and the others. QEMU does
/// not check this.
@inline(__always) public func fenceForTableWalkers() {
    #if arch(x86_64)
    amd64_full_fence()
    #elseif arch(arm64)
    // A `dmb` orders what CPUs do, and not the walks.
    arm64_dsb_ish()
    #elseif arch(riscv64)
    riscv_fence()
    #endif
}

/// After each sequentially consistent store, so that no later load overtakes it. arm64 promises
/// that for `stlr` and `ldar`, but QEMU on an x86 host does not keep it (seen with 11.1.3: a
/// thread went to sleep and missed its wake-up). The other ISAs' stores have a fence.
@inline(__always) public func fenceAfterOrderedStore() {
    #if arch(arm64)
    // A `dmb ish`.
    atomicMemoryFence(ordering: .sequentiallyConsistent)
    #endif
}

#if !arch(riscv64)
/// Only riscv64's `publish` has harts to name.
public func fenceThisCpuOnPublish<C: StaysPut & ~Copyable>(_ context: inout C) {}
#endif

#if arch(x86_64)
/// x86 has no such instruction: `remoteInvalidation` says so.
public func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {
    panic("amd64 invalidates other CPUs by interrupts")
}
#endif

/// The counter's ticks in a second, roughly: for messages only, until the timer is measured.
public var roughCounterFrequency: UInt64 {
    #if arch(x86_64)
    3_000_000_000
    #elseif arch(arm64)
    arm64_read_frequency()
    #elseif arch(riscv64)
    10_000_000  // QEMU's machine
    #endif
}
#endif
