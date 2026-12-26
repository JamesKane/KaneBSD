// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Vfs

// Descriptors, and what moves through them.

/// A descriptor is a C `int`: what the register has above it does not count.
private func descriptor(_ word: UInt) -> Descriptor { Descriptor(Int32(truncatingIfNeeded: word)) }

public struct Umask: CallDecoding {
    /// Stock's `ALLPERMS`: the bits above are dropped, without an error.
    public let mask: UInt16
    public init(_ words: borrowing SyscallWords) throws(Errno) { mask = UInt16(truncatingIfNeeded: words[0]) & 0o7777 }
}

public struct Close: CallDecoding {
    public let file: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) { file = descriptor(words[0]) }
}

public struct Dup: CallDecoding {
    public let file: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) { file = descriptor(words[0]) }
}

public struct Dup2: CallDecoding {
    public let from: Descriptor
    public let to: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        from = descriptor(words[0])
        to = descriptor(words[1])
    }
}

/// The length of one `read` or `write`: `EINVAL` above stock's `IOSIZE_MAX`, before the
/// descriptor is looked at.
private func length(_ word: UInt) throws(Errno) -> Int {
    guard let length = Int(exactly: word) else { throw .EINVAL }
    return length
}

public struct Read: CallDecoding {
    public let file: Descriptor
    public let buffer: UserOutput
    public let count: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        buffer = UserOutput(truncatingIfNeeded: words[1])
        count = try length(words[2])
    }
}

public struct Write: CallDecoding {
    public let file: Descriptor
    public let buffer: UserInput
    public let count: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        buffer = UserInput(truncatingIfNeeded: words[1])
        count = try length(words[2])
    }
}

/// The array of `struct iovec` of `readv` and `writev`.
public struct VectorList: BitwiseCopyable {
    /// Stock's `UIO_MAXIOV`.
    public static var most: Int { 1024 }
    public let start: UserInput
    public let count: Int

    /// The count is a `u_int`.
    init(_ start: UInt, _ count: UInt) throws(Errno) {
        self.start = UserInput(truncatingIfNeeded: start)
        self.count = Int(UInt32(truncatingIfNeeded: count))
        if self.count > Self.most { throw .EINVAL }
    }
}

public struct Readv: CallDecoding {
    public let file: Descriptor
    public let vectors: VectorList
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        vectors = try VectorList(words[1], words[2])
    }
}

public struct Writev: CallDecoding {
    public let file: Descriptor
    public let vectors: VectorList
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        vectors = try VectorList(words[1], words[2])
    }
}
