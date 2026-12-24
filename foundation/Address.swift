// SPDX-License-Identifier: BSD-2-Clause

/// What an address is an address in.
public enum Physical {}
public enum KernelVirtual {}
public enum UserVirtual {}
/// As a device sees memory, after any IOMMU.
public enum Bus {}

/// An address in one space. Those of two spaces do not mix.
public struct Address<Space>: Comparable, BitwiseCopyable, Sendable {
    public let rawValue: UInt64

    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }

    @inline(__always) public static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }

    /// Nil when the sum does not fit.
    @inline(__always) public func advanced(by distance: UInt64) -> Self? {
        let (sum, overflow) = rawValue.addingReportingOverflow(distance)
        return overflow ? nil : Self(sum)
    }

    /// For a distance written in the source. Traps when the sum does not fit.
    @inline(__always) public static func + (address: Self, distance: LiteralDistance) -> Self {
        Self(address.rawValue + distance.rawValue)
    }

    /// Nil when `start` is above this address.
    @inline(__always) public func distance(from start: Self) -> UInt64? {
        self < start ? nil : rawValue &- start.rawValue
    }

    /// `alignment` is a power of two.
    @inline(__always) public func isAligned(to alignment: UInt64) -> Bool { rawValue & (alignment &- 1) == 0 }

    @inline(__always) public func roundedDown(to alignment: UInt64) -> Self { Self(rawValue & ~(alignment &- 1)) }
}

/// Physical memory from `base`. Whoever makes one from outside checks that `base + size`
/// fits in 64 bits.
public struct PhysicalRange: Equatable, BitwiseCopyable, Sendable {
    public let base: Address<Physical>
    public let size: UInt64

    @inline(__always) public init(base: Address<Physical>, size: UInt64) {
        self.base = base
        self.size = size
    }
}

/// Only a literal becomes one, so a number from outside cannot reach the trapping `+`.
public struct LiteralDistance: ExpressibleByIntegerLiteral {
    let rawValue: UInt64
    @inline(__always) public init(integerLiteral value: UInt64) { rawValue = value }
}
