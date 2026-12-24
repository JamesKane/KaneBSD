// SPDX-License-Identifier: BSD-2-Clause
#if arch(riscv64)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// Starting a hart (docs/lld/kernel-layout.md, Starting a CPU). One at a time: CPU 0 makes
// the start table once, and then for each hart prepares the start block, asks for the hart,
// and waits for it or gives up.

/// The hart state management extension of SBI.
private var hartStateManagement: UInt { 0x48534D }

/// Where the start page is in memory, or 0 before there is a start table.
private let startPage = Atomic<UInt64>(0)

/// The linked address of the start page. A start table maps the page one to one, readable
/// and executable, at its physical address.
public var startPageAddress: Address<KernelVirtual> { Address(riscv_secondary_start_address()) }

/// Writes into the start page what a hart needs before it has translation. Once, while the
/// page can still be written: before the change to the final table.
///
/// `root` is the start table's root: its kernel half is the final table's, and its user half
/// maps the start page, which is at `page` in memory, one to one.
@unsafe public func setStartTable(root: Address<Physical>, startPage page: Address<Physical>) {
    riscv_start_set_satp(UInt64(RISCV_SATP_SV39) | root.rawValue >> 12)
    startPage.store(page.rawValue, ordering: .releasing)
}

/// Fills the start block for the hart `id`. `stackTop` is the end of its stack's slot, and
/// `area` its `struct percpu`, filled in but for `kernel_stack_top`. The caller keeps both
/// until the hart has arrived, or `giveUpStart` has said true.
@unsafe public func prepareStart(of id: HardwareId, stackTop: Address<KernelVirtual>, area: UnsafeMutablePointer<percpu>) {
    // Sound: the caller's area, which no hart reads before the offer below.
    unsafe area.pointee.kernel_stack_top = stackTop.rawValue - 16
    riscv_start_offer(id.rawValue, stackTop.rawValue, UInt64(UInt(bitPattern: area)))
}

/// True if the hart has not claimed the start block, and never will.
public func giveUpStart(of id: HardwareId) -> Bool {
    riscv_start_withdraw(id.rawValue)
}

/// Asks firmware to start the hart. That it succeeds does not say that the hart arrives.
public func startCpu(_ id: HardwareId) throws(Errno) {
    let page = startPage.load(ordering: .acquiring)
    guard page != 0 else { throw .ENXIO }
    // What the new hart reads is written before it is asked for. QEMU does not check this.
    riscv_fence()
    let result = riscv_sbi(hartStateManagement, 0, UInt(id.rawValue), UInt(page), 0, 0)
    switch result.error {
    case 0: return
    case -2: throw .EOPNOTSUPP  // SBI_ERR_NOT_SUPPORTED
    case -3: throw .EINVAL      // SBI_ERR_INVALID_PARAM: no such hart
    case -4: throw .EPERM       // SBI_ERR_DENIED
    case -5: throw .EFAULT      // SBI_ERR_INVALID_ADDRESS
    case -6: throw .EALREADY    // SBI_ERR_ALREADY_AVAILABLE
    default: throw .EIO
    }
}

/// What a started hart found when it got to Swift.
public struct Arrival: Sendable {
    /// Its area, from the start block, and what its tp holds.
    public let area: UInt64
    public let threadPointer: UInt64
    /// A frame pointer on its stack.
    public let frame: UInt64
}

private let arrivals = Atomic<UInt32>(0)
private let arrivedArea = Atomic<UInt64>(0)
private let arrivedThreadPointer = Atomic<UInt64>(0)
private let arrivedFrame = Atomic<UInt64>(0)

/// How many harts have got to `secondary_main`.
public func arrivedCpus() -> UInt32 { arrivals.load(ordering: .acquiring) }

/// Of the last one. All zero before the first.
public func lastArrival() -> Arrival {
    // Acquiring: the three below are those of an arrival that was counted.
    _ = arrivedCpus()
    return Arrival(area: arrivedArea.load(ordering: .relaxed), threadPointer: arrivedThreadPointer.load(ordering: .relaxed),
                   frame: arrivedFrame.load(ordering: .relaxed))
}

/// Where secondary_start goes on. A later job gives it real work.
@c @implementation
public func secondary_main(_ area: UnsafeMutablePointer<percpu>) -> Never {
    arrivedArea.store(UInt64(UInt(bitPattern: area)), ordering: .relaxed)
    arrivedThreadPointer.store(riscv_read_tp(), ordering: .relaxed)
    arrivedFrame.store(processor_frame(), ordering: .relaxed)
    // Releasing: whoever sees the count sees the three above.
    arrivals.wrappingAdd(1, ordering: .releasing)
    // Interrupts are masked, and stay so.
    while true { cpu_wait() }
}
#endif
