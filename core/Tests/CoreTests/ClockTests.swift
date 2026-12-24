// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import Testing

/// Against exact arithmetic in 128 bits.
@Suite struct ClockTests {
    static let frequencies: [UInt64] = [
        1_000_000, 1_000_003, 3_579_545, 10_000_000, 24_000_000, 62_500_000, 999_999_999,
        1_000_000_000, 1_000_000_001, 2_999_999_999, 3_799_984_807, 4_999_999_999, 5_000_000_000,
    ]
    private static let second: UInt64 = 1_000_000_000
    /// A hundred years, in nanoseconds.
    private static let century: UInt64 = 36_525 * 86_400 * second

    private func saturated(_ value: UInt128) -> UInt64 { UInt64(clamping: value) }

    private func nanoseconds(_ ticks: UInt64, _ frequency: UInt64) -> UInt64 {
        saturated(UInt128(ticks) * UInt128(Self.second) / UInt128(frequency))
    }

    private func ticks(_ nanoseconds: UInt64, _ frequency: UInt64) -> UInt128 {
        (UInt128(nanoseconds) * UInt128(frequency) + UInt128(Self.second - 1)) / UInt128(Self.second)
    }

    /// The edges of each step, and others at random.
    private func values(_ frequency: UInt64) -> [UInt64] {
        var values: [UInt64] = [0, 1, 2, .max, .max - 1, Self.century, Self.century - 1]
        for base in [frequency, Self.second, frequency &* 1000, Self.second * 1000] {
            values += [base - 1, base, base + 1, 2 * base - 1]
        }
        var random = SystemRandomNumberGenerator()
        for limit in [frequency, 1_000 * Self.second, Self.century, .max] {
            for _ in 0..<2_000 { values.append(.random(in: 0...limit, using: &random)) }
        }
        return values
    }

    @Test(arguments: frequencies) func agreesWithExactArithmetic(_ frequency: UInt64) {
        for boot in [0, 1, 12_345_678_901] as [UInt64] {
            let clock = CounterClock(frequency: frequency, boot: boot)
            var wrong = 0
            for value in values(frequency) {
                let since = value > boot ? value - boot : 0
                if clock.instant(at: value).nanoseconds != nanoseconds(since, frequency) { wrong += 1 }
                if clock.ticks(Duration(nanoseconds: value)) != saturated(ticks(value, frequency)) { wrong += 1 }
                let count = clock.counter(notBefore: Instant(nanoseconds: value))
                if count != saturated(UInt128(boot) + ticks(value, frequency)) { wrong += 1 }
            }
            #expect(wrong == 0, "boot \(boot)")
        }
    }

    /// The count waited for is the first at which the time has come.
    @Test(arguments: frequencies) func firesNotEarlyAndAtTheFirstCount(_ frequency: UInt64) {
        let boot: UInt64 = 987_654_321
        let clock = CounterClock(frequency: frequency, boot: boot)
        var wrong = 0
        for value in values(frequency) where value <= Self.century {
            let instant = Instant(nanoseconds: value)
            let count = clock.counter(notBefore: instant)
            if count == .max { wrong += 1 }
            if clock.instant(at: count) < instant { wrong += 1 }
            if value > 0, clock.instant(at: count - 1) >= instant { wrong += 1 }
        }
        #expect(wrong == 0)
    }

    @Test(arguments: frequencies) func doesNotGoBack(_ frequency: UInt64) {
        let boot: UInt64 = 5_000
        let clock = CounterClock(frequency: frequency, boot: boot)
        var wrong = 0
        // Around whole seconds, where the two parts meet, up to a hundred years on.
        for seconds in [0, 1, 2, 3_600, 3_155_760_000] as [UInt64] {
            let middle = boot + seconds * frequency
            var last = clock.instant(at: middle - 1000)
            for count in middle - 999...middle + 1000 {
                let time = clock.instant(at: count)
                if time < last { wrong += 1 }
                last = time
            }
        }
        #expect(wrong == 0)
        #expect(clock.instant(at: 0) == Instant(nanoseconds: 0))
    }

    @Test func aCenturyFits() {
        let clock = CounterClock(frequency: 5_000_000_000, boot: 1 << 40)
        let end = Instant(nanoseconds: Self.century)
        #expect(clock.instant(at: clock.counter(notBefore: end)) == end)
    }

    @Test func whatDoesNotFitStaysAtTheLargest() {
        #expect(Instant(nanoseconds: .max - 1) + .seconds(1) == Instant(nanoseconds: .max))
        #expect(Duration.seconds(.max).nanoseconds == .max)
        #expect(Duration.milliseconds(3) == Duration.microseconds(3_000))
        #expect(CounterClock(frequency: 18_000_000_000, boot: 0).counter(notBefore: Instant(nanoseconds: .max)) == .max)
    }
}
