// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Vfs

// The calls that change what is said of a file, or ask about it or its filesystem.

/// Which file a change is for.
public enum FileName: BitwiseCopyable {
    case descriptor(Descriptor)
    case path(PathAt, WalkOptions)
}

private func named(_ path: UInt, follows: Bool = true) -> FileName {
    .path(PathAt(path), follows ? .none : .noFollow)
}

/// `fchmodat` and its sisters: a descriptor, a path and `AT_` flags, of which other bits are
/// `EINVAL`.
private func named(_ directory: UInt, _ path: UInt, flags word: UInt) throws(Errno) -> FileName {
    let flags = UInt32(truncatingIfNeeded: word)
    if flags & ~AtFlag.usual != 0 { throw .EINVAL }
    var options = WalkOptions.none
    if flags & AtFlag.symlinkNoFollow != 0 { options = options | .noFollow }
    if flags & AtFlag.resolveBeneath != 0 { options = options | .beneath }
    if flags & AtFlag.emptyPath != 0 { options = options | .emptyPath }
    return .path(PathAt(descriptor(directory), path), options)
}

// MARK: Mode, owner and flags

/// Stock's `ALLPERMS`: the bits above are dropped.
private func mode(_ word: UInt) -> UInt16 { UInt16(truncatingIfNeeded: word) & 0o7777 }

/// A `uid_t`, of which -1 keeps what there is.
private func identity(_ word: UInt) -> UInt32? {
    let value = UInt32(truncatingIfNeeded: word)
    return value == .max ? nil : value
}

public struct ModeChange: BitwiseCopyable {
    public let file: FileName
    public let mode: UInt16
}

public struct Chmod: CallDecoding {
    public let change: ModeChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = ModeChange(file: named(words[0]), mode: mode(words[1]))
    }
}

public struct Lchmod: CallDecoding {
    public let change: ModeChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = ModeChange(file: named(words[0], follows: false), mode: mode(words[1]))
    }
}

public struct Fchmod: CallDecoding {
    public let change: ModeChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = ModeChange(file: .descriptor(descriptor(words[0])), mode: mode(words[1]))
    }
}

public struct Fchmodat: CallDecoding {
    public let change: ModeChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = ModeChange(file: try named(words[0], words[1], flags: words[3]), mode: mode(words[2]))
    }
}

public struct OwnerChange: BitwiseCopyable {
    public let file: FileName
    public let owner: UInt32?
    public let group: UInt32?
}

public struct Chown: CallDecoding {
    public let change: OwnerChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = OwnerChange(file: named(words[0]), owner: identity(words[1]), group: identity(words[2]))
    }
}

public struct Lchown: CallDecoding {
    public let change: OwnerChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = OwnerChange(file: named(words[0], follows: false), owner: identity(words[1]), group: identity(words[2]))
    }
}

public struct Fchown: CallDecoding {
    public let change: OwnerChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = OwnerChange(file: .descriptor(descriptor(words[0])), owner: identity(words[1]), group: identity(words[2]))
    }
}

public struct Fchownat: CallDecoding {
    public let change: OwnerChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = OwnerChange(file: try named(words[0], words[1], flags: words[4]), owner: identity(words[2]),
                             group: identity(words[3]))
    }
}

public struct FlagsChange: BitwiseCopyable {
    public let file: FileName
    public let flags: UInt32

    /// `EOPNOTSUPP` for stock's `VNOVAL`, which no filesystem can keep apart.
    init(_ file: FileName, _ word: UInt) throws(Errno) {
        self.file = file
        flags = UInt32(truncatingIfNeeded: word)
        if flags == .max { throw .EOPNOTSUPP }
    }
}

public struct Chflags: CallDecoding {
    public let change: FlagsChange
    public init(_ words: borrowing SyscallWords) throws(Errno) { change = try FlagsChange(named(words[0]), words[1]) }
}

public struct Lchflags: CallDecoding {
    public let change: FlagsChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = try FlagsChange(named(words[0], follows: false), words[1])
    }
}

public struct Fchflags: CallDecoding {
    public let change: FlagsChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = try FlagsChange(.descriptor(descriptor(words[0])), words[1])
    }
}

public struct Chflagsat: CallDecoding {
    public let change: FlagsChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = try FlagsChange(named(words[0], words[1], flags: words[3]), words[2])
    }
}

// MARK: Times

/// A change of the two times, and the form that the program gives them in.
public struct TimesChange: BitwiseCopyable {
    public let file: FileName
    /// Nil pointer: both are now.
    public let times: UserInput
}

public struct Utimes: CallDecoding {
    public let change: TimesChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = TimesChange(file: named(words[0]), times: UserInput(truncatingIfNeeded: words[1]))
    }
}

public struct Lutimes: CallDecoding {
    public let change: TimesChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = TimesChange(file: named(words[0], follows: false), times: UserInput(truncatingIfNeeded: words[1]))
    }
}

public struct Futimes: CallDecoding {
    public let change: TimesChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = TimesChange(file: .descriptor(descriptor(words[0])), times: UserInput(truncatingIfNeeded: words[1]))
    }
}

public struct Futimesat: CallDecoding {
    public let change: TimesChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = TimesChange(file: .path(PathAt(descriptor(words[0]), words[1]), .none),
                             times: UserInput(truncatingIfNeeded: words[2]))
    }
}

public struct Utimensat: CallDecoding {
    public let change: TimesChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = TimesChange(file: try named(words[0], words[1], flags: words[3]),
                             times: UserInput(truncatingIfNeeded: words[2]))
    }
}

public struct Futimens: CallDecoding {
    public let change: TimesChange
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        change = TimesChange(file: .descriptor(descriptor(words[0])), times: UserInput(truncatingIfNeeded: words[1]))
    }
}

// MARK: Length

public struct Truncate: CallDecoding {
    public let at: PathAt
    public let size: Int64
    /// `EINVAL` for a length below 0, before the path is read.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        at = PathAt(words[0])
        size = Int64(bitPattern: UInt64(words[1]))
        if size < 0 { throw .EINVAL }
    }
}

// MARK: Filesystems

public struct Statfs: CallDecoding {
    public let at: PathAt
    public let buffer: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        at = PathAt(words[0])
        buffer = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct Fstatfs: CallDecoding {
    public let file: Descriptor
    public let buffer: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        buffer = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct Getfsstat: CallDecoding {
    /// 0: only the count is wanted.
    public let buffer: UserOutput
    public let size: Int
    /// `EINVAL` for a size below 0, and for a mode that is neither `MNT_WAIT` nor
    /// `MNT_NOWAIT`.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        buffer = UserOutput(truncatingIfNeeded: words[0])
        size = try length(words[1])
        let mode = Int32(truncatingIfNeeded: words[2])
        if mode != 1 && mode != 2 { throw .EINVAL }
    }
}

public struct Pathconf: CallDecoding {
    public let file: FileName
    public let name: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = named(words[0])
        name = Int32(truncatingIfNeeded: words[1])
    }
}

public struct Lpathconf: CallDecoding {
    public let file: FileName
    public let name: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = named(words[0], follows: false)
        name = Int32(truncatingIfNeeded: words[1])
    }
}

public struct Fpathconf: CallDecoding {
    public let file: Descriptor
    public let name: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = descriptor(words[0])
        name = Int32(truncatingIfNeeded: words[1])
    }
}
