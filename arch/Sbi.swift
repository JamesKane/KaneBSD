// SPDX-License-Identifier: BSD-2-Clause
#if arch(riscv64)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// What firmware does for S-mode: interrupts between harts, and the timer, where the hart
// does not have Sstc.

private let hasSstc = Atomic<Bool>(false)
private let rate = Atomic<UInt64>(0)

/// The IPI extension. An interrupt that cannot be raised is lost: the hart is not there.
func sendSoftwareInterrupt(to hart: HardwareId) {
    _ = riscv_sbi(0x73_5049, 0, 1, UInt(hart.rawValue), 0, 0)
}

/// `time`, at the rate that the machine's description gives.
public enum TimeCounter: Counter {
    @inline(__always) public static func read() -> UInt64 { cpu_counter() }

    public static var frequency: UInt64 { rate.load(ordering: .relaxed) }

    public static func start(_ described: UInt64?) throws(Errno) {
        guard let described, described != 0 else { throw .ENXIO }
        rate.store(described, ordering: .relaxed)
    }
}

public enum SbiTimer: EventTimer {
    /// Before the first `startHere`: whether every hart has Sstc.
    public static func prepare(sstc: Bool) { hasSstc.store(sstc, ordering: .relaxed) }

    public static func startHere<C: StaysPut & ~Copyable>(_ context: inout C) { set(nil) }

    /// A time that has passed interrupts at once. Setting a time takes the last interrupt
    /// back.
    public static func set(_ at: UInt64?) {
        if hasSstc.load(ordering: .relaxed) {
            riscv_write_stimecmp(at ?? .max)
        } else {
            // The TIME extension.
            _ = riscv_sbi(0x5449_4d45, 0, UInt(at ?? .max), 0, 0, 0)
        }
    }
}
#endif
