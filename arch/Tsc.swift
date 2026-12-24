// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The time stamp counter, amd64's counter. Its frequency is what CPUID says, and is
// otherwise measured against a clock whose rate is known.

/// A clock of a known rate, which a PC has.
public enum ReferenceClock: BitwiseCopyable {
    /// The HPET's mapped registers.
    case hpet(Address<KernelVirtual>)
    /// ACPI's power-management timer, which counts in 24 or in 32 bits.
    case powerTimerPort(UInt16, isWide: Bool)
    case powerTimerMemory(Address<KernelVirtual>, isWide: Bool)
}

private let measured = Atomic<UInt64>(0)

public enum Tsc: Counter {
    @inline(__always) public static func read() -> UInt64 { amd64_rdtsc_ordered() }

    public static var frequency: UInt64 { measured.load(ordering: .relaxed) }

    /// `ENXIO` when CPUID does not say and there is no clock to measure with, or it stands.
    public static func start(_ reference: ReferenceClock?) throws(Errno) {
        var frequency = frequencyFromCpu
        if frequency == nil, let reference { frequency = measure(reference) }
        guard let frequency else { throw .ENXIO }
        measured.store(frequency, ordering: .relaxed)
    }

    /// From the crystal's rate and the ratio, or from the hypervisor's leaf. The CPU's base
    /// frequency of leaf 0x16 is rounded, and is not used.
    public static var frequencyFromCpu: UInt64? {
        if amd64_cpuid(0, 0).eax >= 0x15 {
            let leaf = amd64_cpuid(0x15, 0)
            if leaf.eax != 0, leaf.ebx != 0, leaf.ecx != 0 { return UInt64(leaf.ecx) * UInt64(leaf.ebx) / UInt64(leaf.eax) }
        }
        // In a virtual machine: the rate in kHz, where the host gives that leaf.
        if amd64_cpuid(1, 0).ecx & 1 << 31 != 0, amd64_cpuid(0x4000_0000, 0).eax >= 0x4000_0010 {
            let kilohertz = amd64_cpuid(0x4000_0010, 0).eax
            if kilohertz != 0 { return UInt64(kilohertz) * 1000 }
        }
        return nil
    }

    /// Ten milliseconds, three times, and the one in the middle. Nil when the clock stands.
    public static func measure(_ reference: ReferenceClock) -> UInt64? {
        let rate: UInt64
        let mask: UInt64
        switch reference {
        case .hpet(let registers):
            // The period in femtoseconds, at most 100 ns.
            let period = UInt64(device_read32(registers.rawValue + 4))
            guard period != 0, period <= 100_000_000 else { return nil }
            rate = 1_000_000_000_000_000 / period
            mask = 0xffff_ffff
            // The main counter runs.
            device_write32(registers.rawValue + 0x10, device_read32(registers.rawValue + 0x10) | 1)
        case .powerTimerPort(_, let isWide), .powerTimerMemory(_, let isWide):
            rate = 3_579_545
            mask = isWide ? 0xffff_ffff : 0x00ff_ffff
        }
        var results = InlineArray<3, UInt64>(repeating: 0)
        for attempt in 0..<3 {
            var last = value(of: reference) & mask
            let start = read()
            var ticks: UInt64 = 0
            var looks = 0
            while ticks < rate / 100 {
                let now = value(of: reference) & mask
                ticks += (now &- last) & mask
                last = now
                looks += 1
                if looks > 10_000_000 { return nil }
            }
            let taken = read() &- start
            results[attempt] = taken * rate / ticks
        }
        let (a, b, c) = (results[0], results[1], results[2])
        return max(min(a, b), min(max(a, b), c))
    }

    private static func value(of reference: ReferenceClock) -> UInt64 {
        switch reference {
        case .hpet(let registers): UInt64(device_read32(registers.rawValue + 0xf0))
        case .powerTimerPort(let port, _): UInt64(amd64_inl(port))
        case .powerTimerMemory(let register, _): UInt64(device_read32(register.rawValue))
        }
    }
}
#endif
