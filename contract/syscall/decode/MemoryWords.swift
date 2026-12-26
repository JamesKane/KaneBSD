// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Memory: stock's checks that look at the words alone, in stock's order (sys/vm/vm_mmap.c).

private var pageMask: UInt64 { 4095 }

/// The pages that the bytes from `address` touch, as stock's rounding of `munmap` and its
/// sisters: nil when the end is beyond every address.
public struct Pages: Equatable, Sendable {
    public let start: UInt64
    public let count: UInt64
    public init?(_ address: UInt64, _ length: UInt64) {
        start = address & ~pageMask
        let (end, overflow) = address.addingReportingOverflow(length)
        if overflow || end > UInt64.max - pageMask { return nil }
        count = (end + pageMask - start) >> 12
    }
}

public struct Mmap: CallDecoding {
    public static var shared: UInt32 { 0x1 }
    public static var privately: UInt32 { 0x2 }
    public static var fixed: UInt32 { 0x10 }
    public static var stack: UInt32 { 0x400 }
    public static var anonymous: UInt32 { 0x1000 }
    public static var guardPages: UInt32 { 0x2000 }
    public static var exclusive: UInt32 { 0x4000 }
    public static var below2G: UInt32 { 0x80000 }
    public static var alignmentMask: UInt32 { 0xff00_0000 }

    /// Where, or a hint. With `fixed` it is where the mapping's first page is.
    public let address: UInt64
    /// What the program asked for, with what was before it in its first page.
    public let size: UInt64
    /// How far into its first page the answer points.
    public let inPage: UInt64
    public let protection: UInt32
    public let maximum: UInt32
    public let flags: UInt32
    public let file: Int32
    /// A multiple of the page size.
    public let offset: UInt64
    /// A power of 2 in pages.
    public let alignment: UInt64

    public func has(_ flag: UInt32) -> Bool { flags & flag != 0 }

    public init(_ words: borrowing SyscallWords) throws(Errno) {
        var address = UInt64(words[0])
        let length = UInt64(words[1])
        var protection = unsigned(words[2])
        var flags = unsigned(words[3])
        file = int(words[4])
        var offset = UInt64(words[5])
        // `PROT_MAX` is in the second three bits of the upper half.
        if protection & ~(7 | 7 << 16) != 0 { throw .EINVAL }
        var maximum = protection >> 16 & 7
        protection &= 7
        if maximum != 0 && protection & ~maximum != 0 { throw .ENOTSUP }
        if maximum == 0 { maximum = 7 }
        // `MAP_RESERVED0020` and `0040`: old binaries pass them.
        flags &= ~0x60
        if length == 0 { throw .EINVAL }
        if flags & Self.anonymous != 0 && (file != -1 || offset != 0) { throw .EINVAL }
        if flags & Self.stack != 0 {
            if file != -1 || protection & 3 != 3 { throw .EINVAL }
            flags |= Self.anonymous
            offset = 0
        }
        // `HASSEMAPHORE`, `NOSYNC`, `NOCORE` and `PREFAULT_READ` change nothing here.
        let known: UInt32 = Self.shared | Self.privately | Self.fixed | 0x200 | Self.stack | 0x800 | Self.anonymous
            | Self.guardPages | Self.exclusive | 0x20000 | 0x40000 | Self.below2G | Self.alignmentMask
        if flags & ~known != 0 { throw .EINVAL }
        if flags & Self.exclusive != 0 && flags & Self.fixed == 0 { throw .EINVAL }
        if flags & Self.shared != 0 && flags & Self.privately != 0 { throw .EINVAL }
        if flags & Self.guardPages != 0 {
            let allowed = Self.fixed | Self.guardPages | Self.exclusive | Self.below2G | Self.alignmentMask
            if protection != 0 || file != -1 || offset != 0 || flags & ~allowed != 0 { throw .EINVAL }
        }
        let inPage = offset & pageMask
        offset -= inPage
        let (sum, overflow) = length.addingReportingOverflow(inPage)
        if overflow || sum > UInt64.max - pageMask { throw .ENOMEM }
        let size = (sum + pageMask) & ~pageMask
        // `MAP_ALIGNED(n)`; 1 is `MAP_ALIGNED_SUPER`, which is a wish.
        var alignment: UInt64 = 1
        let bits = flags >> 24
        if bits > 1 {
            if bits >= 64 || bits < 12 { throw .EINVAL }
            alignment = 1 << UInt64(bits - 12)
        }
        if flags & Self.fixed != 0 {
            // The first page is where the address says, less what was before it in the page.
            address &-= inPage
            if address & pageMask != 0 { throw .EINVAL }
            let (end, over) = address.addingReportingOverflow(size)
            if over { throw .EINVAL }
            if flags & Self.below2G != 0 && end > 1 << 31 { throw .EINVAL }
        } else if flags & Self.below2G != 0 {
            let (end, over) = address.addingReportingOverflow(size)
            if over || end > 1 << 31 { address = 0 }
        }
        self.address = address
        self.size = size
        self.inPage = inPage
        self.protection = protection
        self.maximum = maximum
        self.flags = flags
        self.offset = offset
        self.alignment = alignment
    }
}

public struct Munmap: CallDecoding {
    public let pages: Pages
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        if words[1] == 0 { throw .EINVAL }
        guard let pages = Pages(UInt64(words[0]), UInt64(words[1])) else { throw .EINVAL }
        self.pages = pages
    }
}

public struct Mprotect: CallDecoding {
    public let pages: Pages
    public let protection: UInt32
    /// `PROT_MAX`, if one was given.
    public let maximum: UInt32?
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        let raw = unsigned(words[2])
        if raw & ~(7 | 7 << 16) != 0 { throw .EINVAL }
        guard let pages = Pages(UInt64(words[0]), UInt64(words[1])) else { throw .EINVAL }
        self.pages = pages
        protection = raw & 7
        maximum = raw >> 16 & 7 == 0 ? nil : raw >> 16 & 7
        if let maximum, protection & ~maximum != 0 { throw .ENOTSUP }
    }
}

public struct Minherit: CallDecoding {
    public let pages: Pages
    /// `INHERIT_SHARE` 0, `_COPY` 1, `_NONE` 2, `_ZERO` 3.
    public let inheritance: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        guard let pages = Pages(UInt64(words[0]), UInt64(words[1])) else { throw .EINVAL }
        self.pages = pages
        inheritance = int(words[2])
        if inheritance < 0 || inheritance > 3 { throw .EINVAL }
    }
}

public struct Madvise: CallDecoding {
    public let address: UInt64
    public let length: UInt64
    /// 0 to 9, or `MADV_PROTECT` (10).
    public let behaviour: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        address = UInt64(words[0])
        length = UInt64(words[1])
        behaviour = int(words[2])
    }
}

public struct Mincore: CallDecoding {
    public let address: UInt64
    public let length: UInt64
    public let vector: UInt
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        address = UInt64(words[0])
        length = UInt64(words[1])
        vector = words[2]
    }
}

public struct Msync: CallDecoding {
    public let pages: Pages
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        guard let pages = Pages(UInt64(words[0]), UInt64(words[1])) else { throw .EINVAL }
        self.pages = pages
        // `MS_ASYNC` with `MS_INVALIDATE`. Stock looks at no other bit.
        if int(words[2]) & 3 == 3 { throw .EINVAL }
    }
}

public struct Mlock: CallDecoding {
    public let address: UInt64
    public let length: UInt64
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        address = UInt64(words[0])
        length = UInt64(words[1])
    }
}

public struct Munlock: CallDecoding {
    public let address: UInt64
    public let length: UInt64
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        address = UInt64(words[0])
        length = UInt64(words[1])
    }
}

public struct Mlockall: CallDecoding {
    public let how: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) { how = int(words[0]) }
}

public struct Munlockall: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct Break: CallDecoding {
    public let address: UInt64
    public init(_ words: borrowing SyscallWords) throws(Errno) { address = UInt64(words[0]) }
}
