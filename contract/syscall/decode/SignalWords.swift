// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Signals: what is sent, and what a thread does with them.

public struct Kill: CallDecoding {
    public let pid: Int32
    public let number: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        pid = int(words[0])
        number = int(words[1])
    }
}

public struct Sigqueue: CallDecoding {
    public let pid: Int32
    public let number: Int32
    /// `__SIGQUEUE_TID`: `pid` is a thread of the caller's process.
    public let isThread: Bool
    public let value: UInt64
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        pid = int(words[0])
        let raw = unsigned(words[1])
        isThread = raw & 0x8000_0000 != 0
        number = Int32(bitPattern: raw & 0x7fff_ffff)
        value = UInt64(words[2])
    }
}

public struct ThrKill: CallDecoding {
    /// A `long`: -1 is every other thread.
    public let thread: Int
    public let number: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        thread = Int(bitPattern: words[0])
        number = int(words[1])
    }
}

public struct ThrKill2: CallDecoding {
    public let pid: Int32
    public let thread: Int
    public let number: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        pid = int(words[0])
        thread = Int(bitPattern: words[1])
        number = int(words[2])
    }
}

public struct Sigaction: CallDecoding {
    public let number: Int32
    public let new: UserInput
    public let old: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        number = int(words[0])
        new = input(words[1])
        old = output(words[2])
    }
}

public struct Sigprocmask: CallDecoding {
    public let how: Int32
    public let new: UserInput
    public let old: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        how = int(words[0])
        new = input(words[1])
        old = output(words[2])
    }
}

public struct Sigpending: CallDecoding {
    public let set: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) { set = output(words[0]) }
}

public struct Sigsuspend: CallDecoding {
    public let mask: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) { mask = input(words[0]) }
}

public struct Sigaltstack: CallDecoding {
    public let new: UserInput
    public let old: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        new = input(words[0])
        old = output(words[1])
    }
}

public struct Sigreturn: CallDecoding {
    public let context: UInt64
    public init(_ words: borrowing SyscallWords) throws(Errno) { context = UInt64(words[0]) }
}

public struct Sigwait: CallDecoding {
    public let set: UserInput
    public let number: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        set = input(words[0])
        number = output(words[1])
    }
}

public struct Sigwaitinfo: CallDecoding {
    public let set: UserInput
    public let info: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        set = input(words[0])
        info = output(words[1])
    }
}

public struct Sigtimedwait: CallDecoding {
    public let set: UserInput
    public let info: UserOutput
    public let timeout: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        set = input(words[0])
        info = output(words[1])
        timeout = input(words[2])
    }
}

/// `sigfastblock`: `SIGFASTBLOCK_SETPTR` (1), `_UNBLOCK` (2) or `_UNSETPTR` (3). `EINVAL`.
public struct Sigfastblock: CallDecoding {
    public let command: Int32
    public let word: UInt64
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        command = int(words[0])
        word = UInt64(words[1])
        if command < 1 || command > 3 { throw .EINVAL }
    }
}
