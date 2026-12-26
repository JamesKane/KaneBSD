// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Processes, their groups and sessions, and waiting for them.

/// A C `int`, and a `u_int`: what the register has above it does not count.
func int(_ word: UInt) -> Int32 { Int32(truncatingIfNeeded: word) }
func unsigned(_ word: UInt) -> UInt32 { UInt32(truncatingIfNeeded: word) }
func input(_ word: UInt) -> UserInput { UserInput(truncatingIfNeeded: word) }
func output(_ word: UInt) -> UserOutput { UserOutput(truncatingIfNeeded: word) }

public struct Fork: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct Vfork: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

/// `rfork`, with the checks of stock's `sys_rfork` and `fork1` that look at the flags alone.
public struct Rfork: CallDecoding {
    public static var copyDescriptors: UInt32 { 1 << 2 }
    public static var process: UInt32 { 1 << 4 }
    public static var shareMemory: UInt32 { 1 << 5 }
    public static var noWait: UInt32 { 1 << 6 }
    public static var cleanDescriptors: UInt32 { 1 << 12 }
    public static var parentWaits: UInt32 { 1 << 31 }

    public let flags: UInt32
    /// `RFSPAWN`, which stands alone.
    public let isSpawn: Bool
    /// `RFTHREAD`, `RFSIGSHARE`, `RFLINUXTHPN` or `RFTSIGZMB`: not built.
    public var asksMore: Bool { flags & (1 << 13 | 1 << 14 | 1 << 16 | 1 << 19) != 0 }

    public init(_ words: borrowing SyscallWords) throws(Errno) {
        let flags = unsigned(words[0])
        // `RFSTOPPED`, `RFHIGHPID` and `RFPROCDESC` are the kernel's.
        if flags & (1 << 17 | 1 << 18 | 1 << 28) != 0 { throw .EINVAL }
        isSpawn = flags == 1 << 31
        if !isSpawn && flags & (1 << 31) != 0 { throw .EINVAL }
        self.flags = flags
        if isSpawn { return }
        // `RFFLAGS`, and the signal of `RFTSIGZMB` in bits 20 to 27.
        let known: UInt32 = 1 << 2 | 1 << 4 | 1 << 5 | 1 << 6 | 1 << 12 | 1 << 13 | 1 << 14 | 1 << 16 | 1 << 19
        if flags & ~(known | 0xff << 20) != 0 { throw .EINVAL }
        if flags & (0xff << 20) != 0 && flags & (1 << 19) == 0 { throw .EINVAL }
        if flags & Self.copyDescriptors != 0 && flags & Self.cleanDescriptors != 0 { throw .EINVAL }
        if flags & (1 << 19) != 0 && flags >> 20 & 0xff > 128 { throw .EINVAL }
    }
}

public struct Wait4: CallDecoding {
    public let pid: Int32
    public let status: UserOutput
    public let options: UInt32
    public let usage: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        pid = int(words[0])
        status = output(words[1])
        options = unsigned(words[2])
        usage = output(words[3])
    }
}

public struct Wait6: CallDecoding {
    public let kind: Int32
    public let id: Int64
    public let status: UserOutput
    public let options: UInt32
    public let usage: UserOutput
    public let info: UserOutput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        kind = int(words[0])
        id = Int64(bitPattern: UInt64(words[1]))
        status = output(words[2])
        options = unsigned(words[3])
        usage = output(words[4])
        info = output(words[5])
    }
}

public struct Getpgrp: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct Setsid: CallDecoding {
    public init(_ words: borrowing SyscallWords) throws(Errno) {}
}

public struct Getpgid: CallDecoding {
    public let pid: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) { pid = int(words[0]) }
}

public struct Getsid: CallDecoding {
    public let pid: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) { pid = int(words[0]) }
}

public struct Setpgid: CallDecoding {
    public let pid: Int32
    public let group: Int32
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        pid = int(words[0])
        group = int(words[1])
    }
}

/// `MAXLOGNAME`.
public var loginNameBytes: Int { 33 }

public struct Getlogin: CallDecoding {
    public let name: UserOutput
    /// At most `MAXLOGNAME`, whatever was said.
    public let length: Int
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        name = output(words[0])
        length = min(Int(unsigned(words[1])), loginNameBytes)
    }
}

public struct Setlogin: CallDecoding {
    public let name: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) { name = input(words[0]) }
}

/// `procctl`. The data is read by each command.
public struct Procctl: CallDecoding {
    public let kind: Int32
    public let id: Int64
    public let command: Int32
    public let data: UInt
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        kind = int(words[0])
        id = Int64(bitPattern: UInt64(words[1]))
        command = int(words[2])
        data = words[3]
        // `P_PID`, with stock's `PID_MAX`.
        if kind == 0 && (id < 0 || id > 99999) { throw .ESRCH }
    }
}
