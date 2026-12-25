// SPDX-License-Identifier: BSD-2-Clause

// What a program passes to the kernel, before anything has looked at it
// (docs/lld/syscall-path.md, Memory of the program).

/// Addresses that a program passed, by what the kernel does there. Nothing has checked them.
public struct UserInput: BitwiseCopyable, Sendable {
    public let rawValue: UInt
    @inline(__always) public init(truncatingIfNeeded word: UInt) { rawValue = word }
}
public struct UserOutput: BitwiseCopyable, Sendable {
    public let rawValue: UInt
    @inline(__always) public init(truncatingIfNeeded word: UInt) { rawValue = word }
}
public struct UserInOut: BitwiseCopyable, Sendable {
    public let rawValue: UInt
    @inline(__always) public init(truncatingIfNeeded word: UInt) { rawValue = word }
}
/// FreeBSD's table does not say what happens at this one.
public struct UserAddress: BitwiseCopyable, Sendable {
    public let rawValue: UInt
    @inline(__always) public init(truncatingIfNeeded word: UInt) { rawValue = word }
}

/// The number of a request to a file or device, which only L6 can take apart.
public struct ControlCode: Equatable, BitwiseCopyable, Sendable {
    public let rawValue: UInt32
    @inline(__always) public init(_ rawValue: UInt32) { self.rawValue = rawValue }
}

/// Where a program's addresses end, and what stock's copies do with an empty range.
struct UserHalf {
    let end: UInt
    /// Whether the address counts when there is nothing to copy.
    let checksEmpty: Bool

    /// Four levels of tables.
    static var amd64: UserHalf { UserHalf(end: 1 << 47, checksEmpty: true) }
    static var arm64: UserHalf { UserHalf(end: 1 << 48, checksEmpty: false) }
    /// Sv39.
    static var riscv64: UserHalf { UserHalf(end: 1 << 38, checksEmpty: false) }

    #if arch(x86_64)
    static var kernel: UserHalf { amd64 }
    #elseif arch(arm64)
    static var kernel: UserHalf { arm64 }
    #elseif arch(riscv64)
    static var kernel: UserHalf { riscv64 }
    #endif

    func contains(_ start: UInt, count: Int) -> Bool {
        if count == 0 && !checksEmpty { return true }
        guard let size = UInt(exactly: count) else { return false }
        let (last, overflow) = start.addingReportingOverflow(size)
        return !overflow && last <= end
    }
}

/// Bytes that lie inside the user half. Whether anything is mapped there is not known.
/// It is made where stock copies and never in a decoder: a call that copies nothing does not
/// fail for a bad address.
public struct UserRange: BitwiseCopyable, Sendable {
    public let start: UInt
    public let count: Int

    /// Where a program's addresses end.
    public static var end: UInt { UserHalf.kernel.end }

    /// From `start`, `atMost` bytes, or as many as there are before the end of the user half:
    /// for a string, whose length is not known. `EFAULT` when there is none.
    public init(_ start: UInt, atMost: Int) throws(Errno) {
        if start >= UserHalf.kernel.end { throw .EFAULT }
        self.start = start
        count = Int(min(UInt(atMost), UserHalf.kernel.end - start))
    }

    /// `EFAULT` when it overflows or leaves the user half.
    public init(_ start: UInt, count: Int) throws(Errno) {
        if !UserHalf.kernel.contains(start, count: count) { throw .EFAULT }
        self.start = start
        self.count = count
    }
}
