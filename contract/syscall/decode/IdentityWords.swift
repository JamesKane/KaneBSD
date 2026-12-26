// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Who the caller is, and how it ends.

public struct Getpid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}
public struct Getppid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}
public struct Getuid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}
public struct Geteuid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}
public struct Getgid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}
public struct Getegid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}
public struct Issetugid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct ThrSelf: CallDecoding {
    public let id: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) { id = UserOutput(truncatingIfNeeded: words[0]) }
}

/// `_exit`.
public struct Exit: CallDecoding {
    public let status: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) { status = Int32(truncatingIfNeeded: words[0]) }
}

public struct ThrExit: CallDecoding {
    /// Where 1 is stored, for whoever frees the stack. 0 for nowhere.
    public let state: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) { state = UserOutput(truncatingIfNeeded: words[0]) }
}

public struct SchedYield: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct CapEnter: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct CapGetmode: CallDecoding {
    public let mode: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) { mode = UserOutput(truncatingIfNeeded: words[0]) }
}
