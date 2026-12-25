// SPDX-License-Identifier: BSD-2-Clause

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
