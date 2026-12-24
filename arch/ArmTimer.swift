// SPDX-License-Identifier: BSD-2-Clause
#if arch(arm64) && hasFeature(Embedded)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The ARM generic timer. At EL2 with VHE the EL2 physical one, and otherwise the virtual
// one: which interrupt each has is the machine's to say.

private let rate = Atomic<UInt64>(0)
private let isPhysical = Atomic<Bool>(false)

/// The virtual count. With VHE at EL2 its offset is taken as 0, so it is the physical one
/// too, which the EL2 timer compares with.
public enum ArmCounter: Counter {
    @inline(__always) public static func read() -> UInt64 { arm64_read_counter_ordered() }

    public static var frequency: UInt64 { rate.load(ordering: .relaxed) }

    /// `described` corrects what the CPU says, where the description gives a rate.
    public static func start(_ described: UInt64?) throws(Errno) {
        let frequency = described ?? arm64_read_frequency()
        guard frequency != 0 else { throw .ENXIO }
        rate.store(frequency, ordering: .relaxed)
    }
}

public enum ArmTimer: EventTimer {
    /// Before the first `startHere`: the timer's PPI, and whether it is the EL2 physical
    /// one.
    public static func prepare(interrupt ppi: UInt32, isEL2Physical: Bool) {
        isPhysical.store(isEL2Physical, ordering: .relaxed)
        Gic.setTimerInterrupt(ppi)
        timerInterrupt.store(ppi, ordering: .relaxed)
    }

    private static let timerInterrupt = Atomic<UInt32>(0)

    public static func startHere<C: StaysPut & ~Copyable>(_ context: inout C) {
        turnOff()
        Gic.setPrivate(timerInterrupt.load(ordering: .relaxed), isEnabled: true)
    }

    static func turnOff() {
        if isPhysical.load(ordering: .relaxed) { arm64_write_cntp_ctl(0) } else { arm64_write_cntv_ctl(0) }
    }

    /// The interrupt is a level: it is up while the count is at or above the compare value,
    /// so a time that has passed raises it at once, and `set` takes it back.
    public static func set(_ at: UInt64?) {
        guard let at else { return turnOff() }
        // ENABLE, and not masked.
        if isPhysical.load(ordering: .relaxed) {
            arm64_write_cntp_cval(at)
            arm64_write_cntp_ctl(1)
        } else {
            arm64_write_cntv_cval(at)
            arm64_write_cntv_ctl(1)
        }
    }
}
#endif
