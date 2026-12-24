// SPDX-License-Identifier: BSD-2-Clause
#if arch(arm64) && hasFeature(Embedded)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

/// The instruction that reaches the firmware's PSCI. At EL2 it is always `smc`.
public enum PsciCall: Sendable { case hvc, smc }

private let conduit = Atomic<UInt32>(0)

/// Before the first `startCpu`: the machine's description says which.
public func usePsci(_ call: PsciCall) {
    conduit.store(call == .hvc ? 1 : 2, ordering: .relaxed)
}

/// Where the kernel's `address` is in memory, by what the CPU's tables say.
public func physicalAddress(ofKernel address: UInt64) -> UInt64? {
    let result = arm64_translate(address)
    // Bit 0: the translation failed.
    return result & 1 == 0 ? result & 0x0000_ffff_ffff_f000 | address & 0xfff : nil
}

/// The start table's roots: `userHalf` maps the page of `startPage()` one to one, and
/// `kernelHalf` is the final table's TTBR1. Written once, while the page can be written.
public func setStartRoots(userHalf: Address<Physical>, kernelHalf: Address<Physical>) {
    arm64_set_start_roots(userHalf.rawValue, kernelHalf.rawValue)
}

/// The start page's linked address.
public func startPage() -> UInt64 { arm64_start_page_address() }

/// Fills the start block for the CPU that is started next. `stackTop` is the end of its stack.
@unsafe public func prepareStart(of id: HardwareId, stackTop: Address<KernelVirtual>, area: UnsafeMutablePointer<percpu>) {
    // Sound: the caller vouches that the stack and the area are this CPU's alone.
    unsafe arm64_start_offer(id.rawValue, stackTop.rawValue, area)
}

/// Gives up on a CPU. True when it has not claimed the block, and now never will.
public func giveUpStart(of id: HardwareId) -> Bool { arm64_start_take_back(id.rawValue) }

/// The hardware id that the block waits for, or START_NONE or START_ARRIVED.
public func startBlockExpects() -> UInt64 { arm64_start_expected() }

private func firmware(_ function: UInt64, _ first: UInt64, _ second: UInt64, _ third: UInt64) throws(Errno) -> Int64 {
    let call = conduit.load(ordering: .relaxed)
    guard call != 0 else { throw .ENXIO }
    return arm64_firmware_call(call == 2, function, first, second, third)
}

/// PSCI `CPU_ON`. The CPU arrives at `secondary_start`.
public func startCpu(_ id: HardwareId) throws(Errno) {
    guard let entry = physicalAddress(ofKernel: arm64_secondary_entry()) else { throw .EFAULT }
    // The new CPU sees the tables and all that was written before.
    arm64_dsb_ish()
    switch try firmware(0xc400_0003, id.rawValue, entry, 0) {
    case 0: return
    case -1: throw .EOPNOTSUPP
    case -2, -9: throw .EINVAL
    case -3: throw .EPERM
    case -4, -5: throw .EBUSY
    default: throw .EIO
    }
}

/// PSCI `AFFINITY_INFO`: whether the firmware counts the CPU as running.
public func isPoweredOn(_ id: HardwareId) -> Bool {
    do throws(Errno) { return try firmware(0xc400_0004, id.rawValue, 0, 0) == 0 } catch { return false }
}

private let arrivals = Atomic<UInt32>(0)
private let arrivedId = Atomic<UInt32>(0)
private let arrivedFrame = Atomic<UInt64>(0)

/// What the last CPU that arrived saw of itself: its number, from its own area, and an
/// address on its stack.
public struct Arrival: Sendable {
    public let count: UInt32
    public let id: UInt32
    public let stackAddress: UInt64
}

/// How many CPUs have arrived.
public func arrivedCpus() -> UInt32 {
    // Acquiring: pairs with `secondary_main`.
    arrivals.load(ordering: .acquiring)
}

public func lastArrival() -> Arrival {
    // Acquiring: pairs with `secondary_main`.
    let count = arrivals.load(ordering: .acquiring)
    return Arrival(count: count, id: arrivedId.load(ordering: .relaxed), stackAddress: arrivedFrame.load(ordering: .relaxed))
}

/// For now a CPU says that it came, and halts with interrupts masked.
@c @implementation
public func secondary_main(_ area: UnsafeMutablePointer<percpu>) -> Never {
    arrivedId.store(percpu_id(), ordering: .relaxed)
    arrivedFrame.store(processor_frame(), ordering: .relaxed)
    // Releasing: whoever sees the count sees the two above.
    arrivals.wrappingAdd(1, ordering: .releasing)
    while true { cpu_wait() }
}
#endif
