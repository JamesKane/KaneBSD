// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import ArchC
import KernelFoundation
import Synchronization
#endif

// Time since boot, and its relation to the CPU's counter (docs/lld/threads.md, Time). No
// step needs 128 bits: whole seconds and the rest are converted apart.

private var perSecond: UInt64 { 1_000_000_000 }

/// A length of time. Ours: Swift's divides 128-bit numbers. What does not fit stays at the
/// largest, some 584 years.
public struct Duration: Comparable, Sendable {
    public let nanoseconds: UInt64
    public init(nanoseconds: UInt64) { self.nanoseconds = nanoseconds }
    public static func nanoseconds(_ count: UInt64) -> Duration { Duration(nanoseconds: count) }
    public static func microseconds(_ count: UInt64) -> Duration { times(count, 1_000) }
    public static func milliseconds(_ count: UInt64) -> Duration { times(count, 1_000_000) }
    public static func seconds(_ count: UInt64) -> Duration { times(count, perSecond) }
    public static func < (left: Duration, right: Duration) -> Bool { left.nanoseconds < right.nanoseconds }
    private static func times(_ count: UInt64, _ unit: UInt64) -> Duration {
        let (product, isOver) = count.multipliedReportingOverflow(by: unit)
        return Duration(nanoseconds: isOver ? .max : product)
    }
}

/// A point in time, since boot.
public struct Instant: Comparable, Sendable {
    public let nanoseconds: UInt64
    public init(nanoseconds: UInt64) { self.nanoseconds = nanoseconds }
    public static func < (left: Instant, right: Instant) -> Bool { left.nanoseconds < right.nanoseconds }
    public static func + (start: Instant, length: Duration) -> Instant {
        let (sum, isOver) = start.nanoseconds.addingReportingOverflow(length.nanoseconds)
        return Instant(nanoseconds: isOver ? .max : sum)
    }
}

/// A counter of a fixed rate, and what it read at boot.
public struct CounterClock: Sendable {
    /// In Hz: not 0, and at most 18 GHz, so that no product below overflows.
    public let frequency: UInt64
    public let boot: UInt64

    public init(frequency: UInt64, boot: UInt64) {
        precondition(frequency != 0 && frequency <= 18_000_000_000)
        self.frequency = frequency
        self.boot = boot
    }

    /// Rounded down, so it never passes what `counter(notBefore:)` waits for. A count from
    /// before boot, as another CPU's may be by a little, is the boot.
    public func instant(at counter: UInt64) -> Instant {
        let ticks = counter > boot ? counter - boot : 0
        let (seconds, rest) = ticks.quotientAndRemainder(dividingBy: frequency)
        let (whole, isOver) = seconds.multipliedReportingOverflow(by: perSecond)
        let (sum, isOverToo) = whole.addingReportingOverflow(rest * perSecond / frequency)
        return Instant(nanoseconds: isOver || isOverToo ? .max : sum)
    }

    /// The first count at which `instant(at:)` is not before `instant`.
    public func counter(notBefore instant: Instant) -> UInt64 {
        let (sum, isOver) = boot.addingReportingOverflow(ticks(Duration(nanoseconds: instant.nanoseconds)))
        return isOver ? .max : sum
    }

    /// Rounded up.
    public func ticks(_ length: Duration) -> UInt64 {
        let (seconds, rest) = length.nanoseconds.quotientAndRemainder(dividingBy: perSecond)
        let (whole, isOver) = seconds.multipliedReportingOverflow(by: frequency)
        let (sum, isOverToo) = whole.addingReportingOverflow((rest * frequency + (perSecond - 1)) / perSecond)
        return isOver || isOverToo ? .max : sum
    }
}

#if hasFeature(Embedded)
/// What the counter read when the kernel began.
private let bootCount = Atomic<UInt64>(0)

/// Once, on the boot CPU, as early as can be: time is counted from here.
public func startClock() {
    #if arch(x86_64)
    let count = Tsc.read()
    #elseif arch(arm64)
    let count = ArmCounter.read()
    #elseif arch(riscv64)
    let count = TimeCounter.read()
    #endif
    // Relaxed: written before there is another CPU.
    bootCount.store(count, ordering: .relaxed)
}

/// The kernel's counter. Only once the platform has started, which knows its rate.
public var counterClock: CounterClock {
    CounterClock(frequency: platform.value.frequency, boot: bootCount.load(ordering: .relaxed))
}

/// Since boot. It does not go back on one CPU; between CPUs it is as good as their counters.
public func now() -> Instant { counterClock.instant(at: KernelWorld().now()) }
#endif
