// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Vfs

// The calls that take a path. The numbers of the flags are those of `sys/fcntl.h`; the call
// tests compare them with stock's answers, and the decoders' tests try every bit.

/// Stock's `AT_` flags.
enum AtFlag {
    static var eaccess: UInt32 { 0x100 }
    static var symlinkNoFollow: UInt32 { 0x200 }
    static var symlinkFollow: UInt32 { 0x400 }
    static var removeDirectory: UInt32 { 0x800 }
    static var resolveBeneath: UInt32 { 0x2000 }
    static var emptyPath: UInt32 { 0x4000 }
    /// What `fstatat`, `fchmodat`, `fchownat`, `utimensat` and `chflagsat` take.
    static var usual: UInt32 { symlinkNoFollow | resolveBeneath | emptyPath }
}

/// A path, and the descriptor that a relative one starts at.
public struct PathAt: BitwiseCopyable {
    /// Stock's `AT_FDCWD`: the working directory.
    public static var workingDirectory: Descriptor { Descriptor(-100) }
    public let directory: Descriptor
    public let path: UserInput

    init(_ directory: Descriptor, _ path: UInt) {
        self.directory = directory
        self.path = UserInput(truncatingIfNeeded: path)
    }

    /// A path from the working directory.
    init(_ path: UInt) { self.init(Self.workingDirectory, path) }
}

/// The `AT_` flags of a call, of which `allowed` are its own: `EINVAL` for another.
private func atFlags(_ word: UInt, _ allowed: UInt32) throws(Errno) -> UInt32 {
    let flags = UInt32(truncatingIfNeeded: word)
    if flags & ~allowed != 0 { throw .EINVAL }
    return flags
}

/// How the walk goes, from the flags that `fstatat` and its sisters share.
private func walkOptions(_ flags: UInt32) -> WalkOptions {
    var options = WalkOptions.none
    if flags & AtFlag.symlinkNoFollow != 0 { options = options | .noFollow }
    if flags & AtFlag.resolveBeneath != 0 { options = options | .beneath }
    if flags & AtFlag.emptyPath != 0 { options = options | .emptyPath }
    return options
}

/// What `open` asks for, from stock's `O_` flags.
public struct OpenRequest: BitwiseCopyable {
    public let at: PathAt
    public let mode: OpenMode
    public let options: OpenOptions
    /// The permissions of a new file, before the creation mask.
    public let creationMode: UInt16
    public let descriptorFlags: DescriptorFlags
    public let lock: FileLock

    /// Stock's `openflags`: `EINVAL` for a bit that no flag is, for two ways of access, and
    /// for `O_PATH`, which is not built.
    init(_ at: PathAt, _ flagsWord: UInt, _ modeWord: UInt) throws(Errno) {
        self.at = at
        let flags = UInt32(truncatingIfNeeded: flagsWord)
        // Stock's `FUSERALLOWED`.
        if flags & ~0x0fff_8fff != 0 { throw .EINVAL }
        let access = flags & 3
        var mode = OpenMode.none
        // `O_PATH`, and `O_NAMEDATTR`, which no filesystem of ours has.
        if flags & 0x440_0000 != 0 { throw .EINVAL }
        if flags & 0x4_0000 != 0 {
            if access != 0 { throw .EINVAL }
            mode = .run
        } else {
            switch access {
            case 0: mode = .read
            case 1: mode = .write
            case 2: mode = .read | .write
            default: throw .EINVAL
            }
        }
        if flags & 0x4 != 0 { mode = mode | .doNotWait }
        if flags & 0x8 != 0 { mode = mode | .append }
        if flags & 0x40 != 0 { mode = mode | .signals }
        if flags & 0x80 != 0 { mode = mode | .synchronise }
        if flags & 0x100_0000 != 0 { mode = mode | .synchroniseData }
        if flags & 0x1_0000 != 0 { mode = mode | .direct }
        var options = OpenOptions.none
        if flags & 0x100 != 0 { options = options | .noFollow }
        if flags & 0x200 != 0 { options = options | .create }
        if flags & 0x400 != 0 { options = options | .truncate }
        if flags & 0x800 != 0 { options = options | .exclusive }
        if flags & 0x2_0000 != 0 { options = options | .directory }
        if flags & 0x80_0000 != 0 { options = options | .beneath }
        if flags & 0x200_0000 != 0 { options = options | .emptyPath }
        var descriptorFlags = DescriptorFlags.none
        if flags & 0x10_0000 != 0 { descriptorFlags = descriptorFlags | .closeOnExec }
        if flags & 0x800_0000 != 0 { descriptorFlags = descriptorFlags | .closeOnFork }
        self.mode = mode
        self.options = options
        self.descriptorFlags = descriptorFlags
        lock = flags & 0x20 != 0 ? .exclusive : flags & 0x10 != 0 ? .shared : .none
        creationMode = UInt16(truncatingIfNeeded: modeWord) & 0o7777
    }
}

public struct Open: CallDecoding {
    public let request: OpenRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try OpenRequest(PathAt(words[0]), words[1], words[2])
    }
}

public struct Openat: CallDecoding {
    public let request: OpenRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try OpenRequest(PathAt(descriptor(words[0]), words[1]), words[2], words[3])
    }
}

// MARK: Looking

public struct Fstatat: CallDecoding {
    public let at: PathAt
    public let status: UserOutput
    public let options: WalkOptions
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        at = PathAt(descriptor(words[0]), words[1])
        status = UserOutput(truncatingIfNeeded: words[2])
        options = walkOptions(try atFlags(words[3], AtFlag.usual))
    }
}

/// `access` and its sisters.
public struct AccessRequest: BitwiseCopyable {
    public let at: PathAt
    /// Stock's `R_OK` 4, `W_OK` 2 and `X_OK` 1. 0 asks whether the file is there.
    public let wanted: UInt32
    public let options: WalkOptions
    /// With the effective identities, and not the real ones.
    public let isEffective: Bool

    /// The flags are looked at first, then the mode.
    init(_ at: PathAt, _ modeWord: UInt, _ flagsWord: UInt) throws(Errno) {
        let flags = try atFlags(flagsWord, AtFlag.usual | AtFlag.eaccess)
        let wanted = UInt32(truncatingIfNeeded: modeWord)
        if wanted & ~7 != 0 { throw .EINVAL }
        self.at = at
        self.wanted = wanted
        options = walkOptions(flags)
        isEffective = flags & AtFlag.eaccess != 0
    }
}

public struct Access: CallDecoding {
    public let request: AccessRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try AccessRequest(PathAt(words[0]), words[1], 0)
    }
}

public struct Eaccess: CallDecoding {
    public let request: AccessRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try AccessRequest(PathAt(words[0]), words[1], UInt(AtFlag.eaccess))
    }
}

public struct Faccessat: CallDecoding {
    public let request: AccessRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try AccessRequest(PathAt(descriptor(words[0]), words[1]), words[2], words[3])
    }
}

/// `readlink` and `readlinkat`.
public struct ReadlinkRequest: BitwiseCopyable {
    public let at: PathAt
    public let buffer: UserOutput
    public let count: Int

    /// `EINVAL` for a count above stock's `IOSIZE_MAX`, before the path is read.
    init(_ at: PathAt, _ buffer: UInt, _ count: UInt) throws(Errno) {
        self.at = at
        self.buffer = UserOutput(truncatingIfNeeded: buffer)
        self.count = try length(count)
    }
}

public struct Readlink: CallDecoding {
    public let request: ReadlinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try ReadlinkRequest(PathAt(words[0]), words[1], words[2])
    }
}

public struct Readlinkat: CallDecoding {
    public let request: ReadlinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try ReadlinkRequest(PathAt(descriptor(words[0]), words[1]), words[2], words[3])
    }
}

// MARK: Where the process stands

public struct Chdir: CallDecoding {
    public let at: PathAt
    public init(_ words: borrowing SyscallWords) throws(Errno) { at = PathAt(words[0]) }
}

public struct Chroot: CallDecoding {
    public let at: PathAt
    public init(_ words: borrowing SyscallWords) throws(Errno) { at = PathAt(words[0]) }
}

public struct Getcwd: CallDecoding {
    public let buffer: UserOutput
    public let count: Int
    /// `EINVAL` for less than two bytes. No path is longer than `MAXPATHLEN`.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        buffer = UserOutput(truncatingIfNeeded: words[0])
        if words[1] < 2 { throw .EINVAL }
        count = Int(min(words[1], 1024))
    }
}

// MARK: Names

public struct MakeDirectory: BitwiseCopyable {
    public let at: PathAt
    public let mode: UInt16
    init(_ at: PathAt, _ mode: UInt) {
        self.at = at
        self.mode = UInt16(truncatingIfNeeded: mode) & 0o7777
    }
}

public struct Mkdir: CallDecoding {
    public let request: MakeDirectory
    public init(_ words: borrowing SyscallWords) throws(Errno) { request = MakeDirectory(PathAt(words[0]), words[1]) }
}

public struct Mkdirat: CallDecoding {
    public let request: MakeDirectory
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = MakeDirectory(PathAt(descriptor(words[0]), words[1]), words[2])
    }
}

public struct Mkfifo: CallDecoding {
    public let request: MakeDirectory
    public init(_ words: borrowing SyscallWords) throws(Errno) { request = MakeDirectory(PathAt(words[0]), words[1]) }
}

public struct Mkfifoat: CallDecoding {
    public let request: MakeDirectory
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = MakeDirectory(PathAt(descriptor(words[0]), words[1]), words[2])
    }
}

public struct Mknodat: CallDecoding {
    public enum Kind: BitwiseCopyable, Equatable { case fifo, character, block, whiteout }
    public let at: PathAt
    public let kind: Kind
    public let mode: UInt16
    public let device: UInt64
    /// `EINVAL` for a type of file that it does not make, and for a fifo with a device.
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        at = PathAt(descriptor(words[0]), words[1])
        let type = UInt32(truncatingIfNeeded: words[2]) & 0o170000
        device = UInt64(words[3])
        mode = UInt16(truncatingIfNeeded: words[2]) & 0o7777
        switch type {
        case 0o010000:
            if device != 0 { throw .EINVAL }
            kind = .fifo
        case 0o020000: kind = .character
        case 0o060000: kind = .block
        case 0o160000: kind = .whiteout
        default: throw .EINVAL
        }
    }
}

public struct Rmdir: CallDecoding {
    public let at: PathAt
    public init(_ words: borrowing SyscallWords) throws(Errno) { at = PathAt(words[0]) }
}

public struct Unlink: CallDecoding {
    public let at: PathAt
    public init(_ words: borrowing SyscallWords) throws(Errno) { at = PathAt(words[0]) }
}

/// `unlinkat` and `funlinkat`.
public struct UnlinkRequest: BitwiseCopyable {
    public let at: PathAt
    public let isDirectory: Bool
    public let isBeneath: Bool
    /// What the name must still be of. Nil is stock's `FD_NONE`.
    public let file: Descriptor?

    init(_ at: PathAt, _ flagsWord: UInt, file: Descriptor?) throws(Errno) {
        let flags = try atFlags(flagsWord, AtFlag.removeDirectory | AtFlag.resolveBeneath)
        self.at = at
        isDirectory = flags & AtFlag.removeDirectory != 0
        isBeneath = flags & AtFlag.resolveBeneath != 0
        self.file = file
    }
}

public struct Unlinkat: CallDecoding {
    public let request: UnlinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = try UnlinkRequest(PathAt(descriptor(words[0]), words[1]), words[2], file: nil)
    }
}

public struct Funlinkat: CallDecoding {
    public let request: UnlinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        let file = descriptor(words[2])
        // Stock's `FD_NONE`.
        request = try UnlinkRequest(PathAt(descriptor(words[0]), words[1]), words[3],
                                    file: file.rawValue == -200 ? nil : file)
    }
}

/// A new name for a file that another path names.
public struct LinkRequest: BitwiseCopyable {
    public let source: PathAt
    public let target: PathAt
    public let options: LinkOptions
}

public struct Link: CallDecoding {
    public let request: LinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        // `link` follows a link that the source ends in.
        request = LinkRequest(source: PathAt(words[0]), target: PathAt(words[1]), options: .followSource)
    }
}

public struct Linkat: CallDecoding {
    public let request: LinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        let flags = try atFlags(words[4], AtFlag.symlinkFollow | AtFlag.resolveBeneath | AtFlag.emptyPath)
        var options = LinkOptions.none
        if flags & AtFlag.symlinkFollow != 0 { options = options | .followSource }
        if flags & AtFlag.resolveBeneath != 0 { options = options | .beneath }
        if flags & AtFlag.emptyPath != 0 { options = options | .emptyPath }
        request = LinkRequest(source: PathAt(descriptor(words[0]), words[1]),
                              target: PathAt(descriptor(words[2]), words[3]), options: options)
    }
}

/// A symbolic link: its text, and where it goes.
public struct SymlinkRequest: BitwiseCopyable {
    public let text: UserInput
    public let at: PathAt
}

public struct Symlink: CallDecoding {
    public let request: SymlinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = SymlinkRequest(text: UserInput(truncatingIfNeeded: words[0]), at: PathAt(words[1]))
    }
}

public struct Symlinkat: CallDecoding {
    public let request: SymlinkRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = SymlinkRequest(text: UserInput(truncatingIfNeeded: words[0]),
                                 at: PathAt(descriptor(words[1]), words[2]))
    }
}

public struct RenameRequest: BitwiseCopyable {
    public let source: PathAt
    public let target: PathAt
    public let noReplace: Bool
    /// Stock's `AT_RENAME_EXCHANGE`, which is not built.
    public let exchange: Bool
}

public struct Rename: CallDecoding {
    public let request: RenameRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = RenameRequest(source: PathAt(words[0]), target: PathAt(words[1]), noReplace: false, exchange: false)
    }
}

public struct Renameat: CallDecoding {
    public let request: RenameRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        request = RenameRequest(source: PathAt(descriptor(words[0]), words[1]),
                                target: PathAt(descriptor(words[2]), words[3]), noReplace: false, exchange: false)
    }
}

public struct Renameat2: CallDecoding {
    public let request: RenameRequest
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        let flags = UInt32(truncatingIfNeeded: words[4])
        if flags & ~3 != 0 || flags == 3 { throw .EINVAL }
        request = RenameRequest(source: PathAt(descriptor(words[0]), words[1]),
                                target: PathAt(descriptor(words[2]), words[3]),
                                noReplace: flags & 1 != 0, exchange: flags & 2 != 0)
    }
}

public struct Revoke: CallDecoding {
    public let at: PathAt
    public init(_ words: borrowing SyscallWords) throws(Errno) { at = PathAt(words[0]) }
}
