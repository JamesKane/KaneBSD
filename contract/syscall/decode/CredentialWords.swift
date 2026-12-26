// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Who a process is, what it may use and how it is scheduled.

/// -1 in the calls that take several identities: that one stays.
private func kept(_ word: UInt) -> UInt32? {
    let id = unsigned(word)
    return id == UInt32.max ? nil : id
}

public struct Setuid: CallDecoding {
    public let id: UInt32
    public init(_ words: borrowing SyscallWords) throws(Errno) { id = unsigned(words[0]) }
}

public struct Seteuid: CallDecoding {
    public let id: UInt32
    public init(_ words: borrowing SyscallWords) throws(Errno) { id = unsigned(words[0]) }
}

public struct Setgid: CallDecoding {
    public let id: UInt32
    public init(_ words: borrowing SyscallWords) throws(Errno) { id = unsigned(words[0]) }
}

public struct Setegid: CallDecoding {
    public let id: UInt32
    public init(_ words: borrowing SyscallWords) throws(Errno) { id = unsigned(words[0]) }
}

public struct Setreuid: CallDecoding {
    public let real, effective: UInt32?
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        real = kept(words[0])
        effective = kept(words[1])
    }
}

public struct Setregid: CallDecoding {
    public let real, effective: UInt32?
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        real = kept(words[0])
        effective = kept(words[1])
    }
}

public struct Setresuid: CallDecoding {
    public let real, effective, saved: UInt32?
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        real = kept(words[0])
        effective = kept(words[1])
        saved = kept(words[2])
    }
}

public struct Setresgid: CallDecoding {
    public let real, effective, saved: UInt32?
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        real = kept(words[0])
        effective = kept(words[1])
        saved = kept(words[2])
    }
}

public struct Getresuid: CallDecoding {
    public let real, effective, saved: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        real = output(words[0])
        effective = output(words[1])
        saved = output(words[2])
    }
}

public struct Getresgid: CallDecoding {
    public let real, effective, saved: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        real = output(words[0])
        effective = output(words[1])
        saved = output(words[2])
    }
}

public struct Getgroups: CallDecoding {
    public let size: Int32
    public let list: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        size = int(words[0])
        list = output(words[1])
    }
}

/// `getgroups` of FreeBSD 14, with the effective group first.
public struct OldGetgroups: CallDecoding {
    public let size: Int32
    public let list: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        size = int(words[0])
        list = output(words[1])
    }
}

/// `NGROUPS_MAX`.
public var mostGroups: Int { 1023 }

private func groupCount(_ word: UInt, most: Int) throws(Errno) -> Int {
    let count = Int(int(word))
    if count < 0 || count > most { throw .EINVAL }
    return count
}

public struct Setgroups: CallDecoding {
    public let count: Int
    public let list: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        count = try groupCount(words[0], most: mostGroups)
        list = input(words[1])
    }
}

public struct OldSetgroups: CallDecoding {
    public let count: Int
    public let list: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        count = try groupCount(words[0], most: mostGroups + 1)
        list = input(words[1])
    }
}

/// `setcred`: flags, a `struct setcred` and its size, which must be that of this kernel's.
public struct Setcred: CallDecoding {
    public static var size: Int { 48 }
    public let flags: UInt32
    public let credential: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        flags = unsigned(words[0])
        credential = input(words[1])
        if words[2] != UInt(Self.size) { throw .EINVAL }
    }
}

public struct Getrlimit: CallDecoding {
    public let which: UInt32
    public let limit: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        which = unsigned(words[0])
        limit = output(words[1])
        if which >= 17 { throw .EINVAL }
    }
}

public struct Setrlimit: CallDecoding {
    /// The number is checked after the copy, as stock does.
    public let which: UInt32
    public let limit: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        which = unsigned(words[0])
        limit = input(words[1])
    }
}

public struct Getrlimitusage: CallDecoding {
    public let which: UInt32
    /// `GETRLIMITUSAGE_EUID`: of the effective user, not the real one.
    public let isEffective: Bool
    public let result: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        which = unsigned(words[0])
        let flags = int(words[1])
        if flags & ~1 != 0 { throw .EINVAL }
        isEffective = flags & 1 != 0
        result = output(words[2])
    }
}

public struct Getpriority: CallDecoding {
    public let which: Int32
    public let who: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        which = int(words[0])
        who = int(words[1])
    }
}

public struct Setpriority: CallDecoding {
    public let which: Int32
    public let who: Int32
    public let priority: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        which = int(words[0])
        who = int(words[1])
        priority = int(words[2])
    }
}

public struct Getrusage: CallDecoding {
    /// `RUSAGE_SELF` (0), `RUSAGE_CHILDREN` (-1) or `RUSAGE_THREAD` (1). `EINVAL`.
    public let who: Int32
    public let usage: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        who = int(words[0])
        usage = output(words[1])
        if who < -1 || who > 1 { throw .EINVAL }
    }
}
