// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Vfs

// More calls on a descriptor.

public struct CloseRange: CallDecoding {
    public let first: UInt32
    public let last: UInt32
    /// `CLOSE_RANGE_CLOEXEC` and `CLOSE_RANGE_CLOFORK`: mark, and do not close.
    public let marks: DescriptorFlags
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        first = UInt32(truncatingIfNeeded: words[0])
        last = UInt32(truncatingIfNeeded: words[1])
        let flags = UInt32(truncatingIfNeeded: words[2])
        if flags & ~0xc != 0 { throw .EINVAL }
        var marks = DescriptorFlags.none
        if flags & 0x4 != 0 { marks = marks | .closeOnExec }
        if flags & 0x8 != 0 { marks = marks | .closeOnFork }
        self.marks = marks
    }
}

public struct Getdtablesize: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct Lseek: CallDecoding {
    public let file: Descriptor
    public let distance: Int64
    /// Judged once the file is known to have an offset.
    public let whence: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        distance = Int64(bitPattern: UInt64(words[1]))
        whence = Int32(truncatingIfNeeded: words[2])
    }
}

/// `pread` and `pwrite`: the position is judged by the file.
public struct PositionedBuffer: BitwiseCopyable {
    public let file: Descriptor
    public let buffer: UInt
    public let count: Int
    public let position: Int64

    init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        buffer = words[1]
        count = try length(words[2])
        position = Int64(bitPattern: UInt64(words[3]))
    }
}

public struct Pread: CallDecoding {
    public let request: PositionedBuffer
    public init(_ words: borrowing SyscallWords) throws(Errno) { request = try PositionedBuffer(words) }
}

public struct Pwrite: CallDecoding {
    public let request: PositionedBuffer
    public init(_ words: borrowing SyscallWords) throws(Errno) { request = try PositionedBuffer(words) }
}

/// `preadv` and `pwritev`.
public struct PositionedVectors: BitwiseCopyable {
    public let file: Descriptor
    public let vectors: VectorList
    public let position: Int64

    init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        vectors = try VectorList(words[1], words[2])
        position = Int64(bitPattern: UInt64(words[3]))
    }
}

public struct Preadv: CallDecoding {
    public let request: PositionedVectors
    public init(_ words: borrowing SyscallWords) throws(Errno) { request = try PositionedVectors(words) }
}

public struct Pwritev: CallDecoding {
    public let request: PositionedVectors
    public init(_ words: borrowing SyscallWords) throws(Errno) { request = try PositionedVectors(words) }
}

public struct Fstat: CallDecoding {
    public let file: Descriptor
    public let status: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        status = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct Getdirentries: CallDecoding {
    public let file: Descriptor
    public let buffer: UserOutput
    public let count: Int
    /// 0: the program does not ask.
    public let base: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        buffer = UserOutput(truncatingIfNeeded: words[1])
        count = try length(words[2])
        base = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct Fchdir: CallDecoding {
    public let file: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) { file = descriptor(words[0]) }
}

public struct Fchroot: CallDecoding {
    public let file: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) { file = descriptor(words[0]) }
}

public struct Ftruncate: CallDecoding {
    public let file: Descriptor
    public let size: Int64
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        size = Int64(bitPattern: UInt64(words[1]))
        if size < 0 { throw .EINVAL }
    }
}

public struct Fsync: CallDecoding {
    public let file: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) { file = descriptor(words[0]) }
}

public struct Fdatasync: CallDecoding {
    public let file: Descriptor
    public init(_ words: borrowing SyscallWords) throws(Errno) { file = descriptor(words[0]) }
}

public struct Sync: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct Flock: CallDecoding {
    public let file: Descriptor
    /// Nil: neither of the three was asked for, which is `EBADF` once the file is known.
    public let lock: FileLock?
    public let doNotWait: Bool
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        let how = UInt32(truncatingIfNeeded: words[1])
        // `LOCK_UN` 8 before `LOCK_EX` 2 before `LOCK_SH` 1. Other bits are not looked at.
        lock = how & 8 != 0 ? FileLock.none : how & 2 != 0 ? .exclusive : how & 1 != 0 ? .shared : nil
        doNotWait = how & 4 != 0
    }
}

public struct Pipe2: CallDecoding {
    public let descriptors: UserOutput
    public let flags: DescriptorFlags
    public let mode: OpenMode
    /// `O_CLOEXEC`, `O_CLOFORK` and `O_NONBLOCK`; `EINVAL` for another.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        descriptors = UserOutput(truncatingIfNeeded: words[0])
        let flags = UInt32(truncatingIfNeeded: words[1])
        if flags & ~0x0810_0004 != 0 { throw .EINVAL }
        var marks = DescriptorFlags.none
        if flags & 0x10_0000 != 0 { marks = marks | .closeOnExec }
        if flags & 0x800_0000 != 0 { marks = marks | .closeOnFork }
        self.flags = marks
        mode = flags & 0x4 != 0 ? .doNotWait : .none
    }
}

public struct Fcntl: CallDecoding {
    public let file: Descriptor
    public let command: Int32
    public let argument: UInt
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        command = Int32(truncatingIfNeeded: words[1])
        argument = words[2]
    }
}

public struct CopyFileRange: CallDecoding {
    public let source: Descriptor
    /// 0: the file's own offset.
    public let sourcePosition: UserInOut
    public let target: Descriptor
    public let targetPosition: UserInOut
    public let count: Int
    /// Stock's flags are only for a kernel, so every one is `EINVAL`.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        source = descriptor(words[0])
        sourcePosition = UserInOut(truncatingIfNeeded: words[1])
        target = descriptor(words[2])
        targetPosition = UserInOut(truncatingIfNeeded: words[3])
        count = words[4] > UInt(Int.max) ? Int.max : Int(words[4])
        if UInt32(truncatingIfNeeded: words[5]) != 0 { throw .EINVAL }
    }
}

// MARK: ioctl

/// Stock's `user_ioctl` before the descriptor is looked at.
public struct IoctlCall: CallDecoding {
    public let file: Descriptor
    public let code: Ioctl
    /// The pointer, or for a code that copies nothing the word itself.
    public let data: UInt
    /// How much is copied, in or out.
    public let size: Int
    /// The `int` of a code that says it has one and copies nothing.
    public let value: Int32?

    /// `ENOTTY` for a number that says neither direction nor that it has none, and for a size
    /// that does not go with what it says.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        // The number is a `u_long` of which 32 bits count.
        code = Ioctl(rawValue: UInt(UInt32(truncatingIfNeeded: words[1])))
        data = words[2]
        let isVoid = code.rawValue & 0x2000_0000 != 0
        if !isVoid && !code.copiesIn && !code.copiesOut { throw .ENOTTY }
        // amd64 has stock's old `_IOC` numbers, which copy in nothing.
        #if arch(x86_64)
        if code.copiesOut && code.size == 0 { throw .ENOTTY }
        #else
        if (code.copiesIn || code.copiesOut) && code.size == 0 { throw .ENOTTY }
        #endif
        if isVoid && code.size > 0 && code.size != 4 { throw .ENOTTY }
        value = isVoid && code.size == 4 ? Int32(truncatingIfNeeded: words[2]) : nil
        size = isVoid ? 0 : code.size
    }
}

// MARK: Capabilities

public struct CapRightsLimit: CallDecoding {
    public let file: Descriptor
    public let rights: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        rights = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct CapRightsGet: CallDecoding {
    public let file: Descriptor
    public let rights: UserOutput
    /// `EINVAL` for another version than 0.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        if Int32(truncatingIfNeeded: words[0]) != 0 { throw .EINVAL }
        file = descriptor(words[1])
        rights = UserOutput(truncatingIfNeeded: words[2])
    }
}

/// Stock's `IOCTLS_MAX_COUNT`.
private var mostCodes: UInt { 256 }

public struct CapIoctlsLimit: CallDecoding {
    public let file: Descriptor
    public let codes: UserInput
    public let count: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        codes = UserInput(truncatingIfNeeded: words[1])
        if words[2] > mostCodes { throw .EINVAL }
        count = Int(words[2])
    }
}

public struct CapIoctlsGet: CallDecoding {
    public let file: Descriptor
    /// 0: only the count is wanted.
    public let codes: UserOutput
    public let most: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        codes = UserOutput(truncatingIfNeeded: words[1])
        most = Int(min(words[2], mostCodes))
    }
}

public struct CapFcntlsLimit: CallDecoding {
    public let file: Descriptor
    public let commands: FcntlRights
    /// `EINVAL` for a bit that is no command's.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        commands = FcntlRights(rawValue: UInt32(truncatingIfNeeded: words[1]))
        if !FcntlRights.all.contains(commands) { throw .EINVAL }
    }
}

public struct CapFcntlsGet: CallDecoding {
    public let file: Descriptor
    public let commands: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        commands = UserOutput(truncatingIfNeeded: words[1])
    }
}
