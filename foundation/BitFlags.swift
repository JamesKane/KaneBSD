// SPDX-License-Identifier: BSD-2-Clause

/// A set of flags in one integer: `.read | .write`.
///
/// Not `OptionSet`, whose `[.read, .write]` is an array, and can allocate.
public protocol BitFlags: Equatable, BitwiseCopyable, Sendable {
    associatedtype RawValue: FixedWidthInteger & BitwiseCopyable
    var rawValue: RawValue { get }
    init(rawValue: RawValue)
}

extension BitFlags {
    @inline(__always) public static var none: Self { Self(rawValue: 0) }
    @inline(__always) public static func | (left: Self, right: Self) -> Self { Self(rawValue: left.rawValue | right.rawValue) }
    @inline(__always) public static func & (left: Self, right: Self) -> Self { Self(rawValue: left.rawValue & right.rawValue) }
    /// Whether all of `flags` are set.
    @inline(__always) public func contains(_ flags: Self) -> Bool { rawValue & flags.rawValue == flags.rawValue }
    @inline(__always) public mutating func remove(_ flags: Self) { self = Self(rawValue: rawValue & ~flags.rawValue) }
}
