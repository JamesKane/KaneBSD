// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What a call of the layer is told: flags and choices, apart from the code that reads them,
// so that the decoders of the system calls compile on the build machine.

/// What a file is open for. It may change (`fcntl`), except for `read`, `write` and `run`.
public struct OpenMode: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var read: OpenMode { OpenMode(rawValue: 1) }
    public static var write: OpenMode { OpenMode(rawValue: 2) }
    /// `O_EXEC`, and `O_SEARCH` for a directory.
    public static var run: OpenMode { OpenMode(rawValue: 4) }
    public static var append: OpenMode { OpenMode(rawValue: 8) }
    public static var doNotWait: OpenMode { OpenMode(rawValue: 16) }
    /// `O_SYNC` and `O_DSYNC`.
    public static var synchronise: OpenMode { OpenMode(rawValue: 32) }
    public static var synchroniseData: OpenMode { OpenMode(rawValue: 64) }
    /// `O_ASYNC`: signals when there is something to read.
    public static var signals: OpenMode { OpenMode(rawValue: 128) }
    /// `O_DIRECT`
    public static var direct: OpenMode { OpenMode(rawValue: 256) }
    /// `FRDAHEAD`, and amd64's `FPOSIXSHM`: they do nothing but be told.
    public static var readAhead: OpenMode { OpenMode(rawValue: 512) }
    public static var sharedMemoryHint: OpenMode { OpenMode(rawValue: 1024) }

    static var fixed: OpenMode { .read | .write | .run }
}

/// What `fcntl`'s `F_GETFD` tells, with the bits of stock's `FD_CLOEXEC` and `FD_CLOFORK`.
public struct DescriptorFlags: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var closeOnExec: DescriptorFlags { DescriptorFlags(rawValue: 1) }
    /// Stock's `FD_RESOLVE_BENEATH`: a path from this directory stays beneath it. Once set
    /// it stays, and copies of the descriptor have it.
    public static var resolveBeneath: DescriptorFlags { DescriptorFlags(rawValue: 2) }
    public static var closeOnFork: DescriptorFlags { DescriptorFlags(rawValue: 4) }
}

/// Which of the `fcntl` commands that need `CAP_FCNTL` a descriptor allows: the bit of each is
/// that of its number.
public struct FcntlRights: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var getStatus: FcntlRights { FcntlRights(rawValue: 1 << 3) }
    public static var setStatus: FcntlRights { FcntlRights(rawValue: 1 << 4) }
    public static var getOwner: FcntlRights { FcntlRights(rawValue: 1 << 5) }
    public static var setOwner: FcntlRights { FcntlRights(rawValue: 1 << 6) }
    public static var all: FcntlRights { .getStatus | .setStatus | .getOwner | .setOwner }
}

/// What `open` says beside what the file is opened for.
public struct OpenOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var create: OpenOptions { OpenOptions(rawValue: 1) }
    public static var exclusive: OpenOptions { OpenOptions(rawValue: 2) }
    public static var truncate: OpenOptions { OpenOptions(rawValue: 4) }
    public static var noFollow: OpenOptions { OpenOptions(rawValue: 8) }
    public static var beneath: OpenOptions { OpenOptions(rawValue: 16) }
    public static var directory: OpenOptions { OpenOptions(rawValue: 32) }
    /// `O_EMPTY_PATH`: an empty path is the descriptor itself.
    public static var emptyPath: OpenOptions { OpenOptions(rawValue: 64) }
}

/// What `linkat` says about its source.
public struct LinkOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `AT_SYMLINK_FOLLOW`
    public static var followSource: LinkOptions { LinkOptions(rawValue: 1) }
    /// `AT_EMPTY_PATH`: an empty source path is the source's descriptor.
    public static var emptyPath: LinkOptions { LinkOptions(rawValue: 2) }
    /// `AT_RESOLVE_BENEATH`, for both paths.
    public static var beneath: LinkOptions { LinkOptions(rawValue: 4) }
}

/// What `open` with `O_CREAT` says.
public struct CreateOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `O_EXCL`
    public static var exclusive: CreateOptions { CreateOptions(rawValue: 1) }
    /// `O_NOFOLLOW`: `EMLINK` for a link that is there.
    public static var noFollow: CreateOptions { CreateOptions(rawValue: 2) }
    /// `O_RESOLVE_BENEATH`
    public static var beneath: CreateOptions { CreateOptions(rawValue: 4) }
}

/// What a call says about its path.
public struct WalkOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// A link that the path ends in is not followed: `O_NOFOLLOW`, `AT_SYMLINK_NOFOLLOW`.
    public static var noFollow: WalkOptions { WalkOptions(rawValue: 1) }
    /// An empty path is the descriptor itself: `AT_EMPTY_PATH`, `O_EMPTY_PATH`.
    public static var emptyPath: WalkOptions { WalkOptions(rawValue: 2) }
    /// Nothing above where the path starts: `AT_RESOLVE_BENEATH`, `O_RESOLVE_BENEATH`.
    public static var beneath: WalkOptions { WalkOptions(rawValue: 4) }
    /// The result must be a directory: `O_DIRECTORY`.
    public static var directory: WalkOptions { WalkOptions(rawValue: 8) }
}

/// What an open file holds.
public enum FileLock: UInt8, BitwiseCopyable, Sendable { case none, shared, exclusive }
