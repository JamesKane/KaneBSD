// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

/// Fills CPU 0's area and the vectors. entry.S calls it before there is a %gs.
@c @implementation
public func amd64_boot_cpu() -> UnsafeMutableRawPointer {
    amd64_idt_init()
    // Sound: entry.S reserves the area in .bss, of the size the header gives, for CPU 0.
    let area = unsafe amd64_boot_area_start()
    // Sound: that area, and four stacks of CPU 0's own, which nothing uses yet.
    _ = unsafe amd64_area_init(area, 0, amd64_apic_id(), amd64_emergency_top(0), amd64_emergency_top(1),
                               amd64_emergency_top(2), amd64_emergency_top(3))
    // Sound: entry.S puts the area to use.
    return unsafe area
}

/// The number of the page that the start code is in, or 0 before it is installed. It is the
/// vector of the start interrupt.
private let startVector = Atomic<UInt32>(0)

/// Puts the start code on its page. `page` is below 1 MiB and not page 0, `at` is where it
/// can be written now, and `root` is the root of the start table, below 4 GiB. That table
/// maps the page one to one, readable and executable, and has the kernel's half.
@unsafe public func installStartCode(on page: Address<Physical>, at: UnsafeMutableRawPointer,
                                     root: Address<Physical>) throws(Errno) {
    guard page.isAligned(to: 4096), page.rawValue != 0, page.rawValue < 1 << 20,
          root.isAligned(to: 4096), root.rawValue < 1 << 32 else { throw .EINVAL }
    // Sound: the caller gives a page that can be written and that nothing else uses.
    unsafe amd64_start_install(at, page.rawValue, root.rawValue)
    startVector.store(UInt32(page.rawValue >> 12), ordering: .releasing)
}

/// Gives the start block to the CPU that `startCpu` is asked for next: its stack's end, and
/// its area, which `amd64_area_init` filled. One CPU starts at a time.
@unsafe public func prepareStart(of id: HardwareId, stackTop: Address<KernelVirtual>, area: UnsafeMutablePointer<percpu>) {
    // Sound: the caller gives a stack and an area that are that CPU's from now on.
    unsafe amd64_start_prepare(id.rawValue, stackTop.rawValue, area)
}

/// Takes the block back. True: the CPU has not claimed it, and never will.
public func giveUpStart(of id: HardwareId) -> Bool {
    amd64_start_give_up(id.rawValue)
}

/// Waits at least this long. Before the counter's rate is known it is taken to be 5 GHz at
/// most, which is rough and safe: on a slower one the wait is longer.
private func delay(microseconds: UInt64) {
    let perMicrosecond = Tsc.frequency == 0 ? 5000 : Tsc.frequency / 1_000_000 + 1
    let start = cpu_counter()
    while cpu_counter() &- start < microseconds * perMicrosecond { processor_pause() }
}

/// Asks the CPU with this APIC id to run the start code: INIT, and the start interrupt
/// twice, as Intel's MultiProcessor Specification says. It returns before the CPU arrives.
///
/// `ENXIO` before `installStartCode`, or with the local APIC off. `EINVAL` for an id that the
/// APIC cannot address. `EIO` when an interrupt is not taken.
public func startCpu(_ id: HardwareId) throws(Errno) {
    let vector = startVector.load(ordering: .acquiring)
    // Once the local APIC's driver runs, it says which mode is on, and where the registers
    // are mapped.
    let mode: UInt32 = LocalApic.isPrepared ? (LocalApic.isExtended ? 2 : 1) : amd64_apic_mode()
    guard vector != 0, mode != 0 else { throw .ENXIO }
    guard id.rawValue < (mode == 2 ? 0xffff_ffff : 0xff) else { throw .EINVAL }
    let destination = UInt32(truncatingIfNeeded: id.rawValue)
    func send(_ command: UInt32) throws(Errno) {
        let isSent = LocalApic.isPrepared ? LocalApic.command(destination, command) : amd64_apic_send(destination, command)
        if !isSent { throw .EIO }
    }
    try send(0xc500)  // INIT, asserted
    try send(0x8500)  // and no longer
    delay(microseconds: 10_000)
    // The second is for a CPU that lost the first. A CPU that runs ignores it.
    for _ in 0..<2 {
        try send(0x4600 | vector)
        delay(microseconds: 200)
    }
}

/// What the last CPU that arrived found.
public struct Arrival: Sendable {
    /// Its id, read through its %gs.
    public let id: UInt32
    public let area: UInt
    /// An address on its stack.
    public let stack: UInt64
}

private let arrivedId = Atomic<UInt32>(0)
private let arrivedStack = Atomic<UInt64>(0)
private let arrivedArea = Atomic<UInt>(0)
private let arrivals = Atomic<UInt32>(0)

public func arrivedCpus() -> UInt32 { arrivals.load(ordering: .acquiring) }

/// Only once `arrivedCpus` has counted it.
public func lastArrival() -> Arrival {
    Arrival(id: arrivedId.load(ordering: .relaxed), area: arrivedArea.load(ordering: .relaxed),
            stack: arrivedStack.load(ordering: .relaxed))
}

/// Where a started CPU goes on, on its stack, with its area and interrupts masked. It says
/// that it is there, and stops: a later job gives it work.
@c @implementation
public func secondary_main(_ area: UnsafeMutablePointer<percpu>) -> Never {
    arrivedId.store(percpu_id(), ordering: .relaxed)
    arrivedStack.store(processor_frame(), ordering: .relaxed)
    arrivedArea.store(UInt(bitPattern: area), ordering: .relaxed)
    // Releasing: whoever sees the count sees the three above.
    arrivals.wrappingAdd(1, ordering: .releasing)
    while true { cpu_wait() }
}
#endif
