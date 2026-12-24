// SPDX-License-Identifier: BSD-2-Clause

/// The number of an `ioctl`, which says how many bytes to copy and in which direction.
public struct Ioctl: Equatable {
    public let rawValue: UInt

    public init(rawValue: UInt) { self.rawValue = rawValue }

    // From sys/ioccom.h. Its macros take arguments, so they do not import.
    public var size: Int { Int(rawValue >> 16 & 0x1fff) }
    public var copiesOut: Bool { rawValue & 0x4000_0000 != 0 }
    public var copiesIn: Bool { rawValue & 0x8000_0000 != 0 }
}
