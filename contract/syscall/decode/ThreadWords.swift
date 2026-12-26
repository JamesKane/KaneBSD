// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Threads, and the plain wait and wake.

/// `thr_new`: a `struct thr_param` and as much of it as the program has.
public struct ThrNew: CallDecoding {
    public static var size: Int { 104 }
    public let parameters: UserInput
    public let count: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        parameters = input(words[0])
        let size = int(words[1])
        if size < 0 || Int(size) > Self.size { throw .EINVAL }
        count = Int(size)
    }
}

public struct ThrSetName: CallDecoding {
    public let thread: Int
    public let name: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        thread = Int(bitPattern: words[0])
        name = input(words[1])
    }
}

public struct ThrSuspend: CallDecoding {
    public let timeout: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) { timeout = input(words[0]) }
}

public struct ThrWake: CallDecoding {
    public let thread: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) { thread = Int(bitPattern: words[0]) }
}

/// `_umtx_op`: of its operations, the plain wait and wake.
public struct UmtxOp: CallDecoding {
    public enum Operation: Equatable, Sendable {
        /// On a `long`, or with `isShort` on an `int`. `isPrivate`: only of this process.
        case wait(isShort: Bool, isPrivate: Bool)
        case wake(isPrivate: Bool)
        /// Wakes all who wait privately on each of a list of words.
        case wakeMany
        /// One that stock has and this kernel has not yet.
        case notBuilt
    }
    public let object: UInt
    public let operation: Operation
    public let value: UInt
    /// The size of what `uaddr2` has.
    public let size: UInt
    public let timeout: UInt

    public init(_ words: borrowing SyscallWords) throws(Errno) {
        object = words[0]
        let raw = unsigned(words[1])
        value = words[2]
        size = words[3]
        timeout = words[4]
        // `UMTX_OP__32BIT` and `UMTX_OP__I386` change the layouts.
        let number = raw & ~0xc000_0000
        // `UMTX_OP_MAX` of stock.
        if number >= 29 { throw .EINVAL }
        operation = if raw & 0xc000_0000 != 0 {
            .notBuilt
        } else {
            switch number {
            // Stock's two reserved ones.
            case 0, 1: throw .EOPNOTSUPP
            case 2: .wait(isShort: false, isPrivate: false)
            case 11: .wait(isShort: true, isPrivate: false)
            case 15: .wait(isShort: true, isPrivate: true)
            case 3: .wake(isPrivate: false)
            case 16: .wake(isPrivate: true)
            case 21: .wakeMany
            default: .notBuilt
            }
        }
    }
}

/// A `timespec` that is not negative, with less than a second of nanoseconds, as
/// nanoseconds, or nil. A time too long for them is the longest.
public func nanoseconds(seconds: Int64, nanoseconds: Int64) -> UInt64? {
    if seconds < 0 || nanoseconds < 0 || nanoseconds >= 1_000_000_000 { return nil }
    let (whole, overflow) = UInt64(seconds).multipliedReportingOverflow(by: 1_000_000_000)
    let (all, more) = whole.addingReportingOverflow(UInt64(nanoseconds))
    return overflow || more ? UInt64.max : all
}
