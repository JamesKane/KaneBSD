// SPDX-License-Identifier: BSD-2-Clause
import Arch

// What the entries of a program's map say (docs/lld/address-spaces.md, The parts).

/// What a program may do with its memory. The bits are FreeBSD's (`PROT_READ` and its
/// sisters). Unlike the kernel's own mappings, one may be writable and executable.
public struct Protection: Equatable, BitwiseCopyable, Sendable {
    public let rawValue: UInt8

    /// Nil for bits that are none of the three.
    public init?(rawValue: UInt8) {
        if rawValue & ~7 != 0 { return nil }
        self.rawValue = rawValue
    }
    private init(_ bits: UInt8) { rawValue = bits }

    public static var none: Protection { Protection(0) }
    public static var read: Protection { Protection(1) }
    public static var write: Protection { Protection(2) }
    public static var execute: Protection { Protection(4) }
    public static var all: Protection { Protection(7) }

    public func contains(_ other: Protection) -> Bool { rawValue & other.rawValue == other.rawValue }
    public func union(_ other: Protection) -> Protection { Protection(rawValue | other.rawValue) }
    public func intersection(_ other: Protection) -> Protection { Protection(rawValue & other.rawValue) }

    public func allows(_ wanted: PageFault.Wanted) -> Bool {
        switch wanted {
        case .read: contains(.read)
        case .write: contains(.write)
        case .execute: contains(.execute)
        }
    }
}

/// What a fork makes of an entry: `minherit`'s words.
public enum Inheritance: UInt8, Sendable { case share, copy, none, zero }

/// Whole pages of a program's half, by number.
public struct UserPages: Equatable, BitwiseCopyable, Sendable {
    public let first: UInt64
    public let count: UInt64
    /// `count` is not 0, and the end does not overflow.
    public init(first: UInt64, count: UInt64) {
        precondition(count > 0 && first <= .max >> 12 && count <= .max >> 12)
        self.first = first
        self.count = count
    }

    /// The first page after it.
    public var end: UInt64 { first + count }
    public var address: UInt64 { first << 12 }
    public func contains(_ page: UInt64) -> Bool { page >= first && page < end }

    /// Nil when they have no page in common.
    public func intersection(_ other: UserPages) -> UserPages? {
        let from = max(first, other.first), to = min(end, other.end)
        return from < to ? UserPages(first: from, count: to - from) : nil
    }
}
