// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Security

/// A kind of file. It never changes in a vnode's life.
public enum VnodeKind: UInt8, BitwiseCopyable, Sendable { case file, directory, link, characterDevice, fifo, socket }

public struct Timestamp: Equatable, BitwiseCopyable, Sendable {
    public var seconds: Int64
    /// Below a thousand million.
    public var nanoseconds: UInt32
    public init(seconds: Int64, nanoseconds: UInt32) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }
    public static var zero: Timestamp { Timestamp(seconds: 0, nanoseconds: 0) }
}

/// What `fstat` tells. L6 makes stock's `struct stat` of it.
public struct FileStatus: BitwiseCopyable, Sendable {
    public var kind: VnodeKind
    /// The low twelve bits of `st_mode`.
    public var mode: UInt16
    public var links: UInt64
    public var owner: UInt32
    public var group: UInt32
    /// The inode number, and the number of its filesystem.
    public var id: UInt64
    public var volume: UInt64
    /// Which device a device's file stands for.
    public var device: UInt64 = 0
    public var size: UInt64
    /// In units of 512 bytes.
    public var blocks: UInt64
    public var blockSize: UInt32
    public var flags: UInt32 = 0
    public var generation: UInt64 = 0
    public var accessed = Timestamp.zero
    public var modified = Timestamp.zero
    public var changed = Timestamp.zero
    public var born = Timestamp.zero

    public init(_ kind: VnodeKind, mode: UInt16, links: UInt64, owner: UInt32, group: UInt32, id: UInt64, volume: UInt64,
                size: UInt64, blocks: UInt64, blockSize: UInt32) {
        self.kind = kind
        self.mode = mode
        self.links = links
        self.owner = owner
        self.group = group
        self.id = id
        self.volume = volume
        self.size = size
        self.blocks = blocks
        self.blockSize = blockSize
    }
}

/// What `chmod`, `chown`, `chflags` and `utimensat` change: whatever is not nil. The layer has
/// asked for permission, and has decided what a change does to the set-ID bits.
public struct StatusChange: BitwiseCopyable, Sendable {
    public var mode: UInt16?
    public var owner: UInt32?
    public var group: UInt32?
    public var flags: UInt32?
    public var accessed: Timestamp?
    public var modified: Timestamp?
    public var born: Timestamp?
    public init() {}
}

/// A file to be made. `group` is the directory's, as on stock.
public struct NewNode: BitwiseCopyable, Sendable {
    public var kind: VnodeKind
    public var mode: UInt16
    public var owner: UInt32
    public var group: UInt32
    /// For a device's file.
    public var device: UInt64 = 0
    public init(_ kind: VnodeKind, mode: UInt16, owner: UInt32, group: UInt32) {
        self.kind = kind
        self.mode = mode
        self.owner = owner
        self.group = group
    }
}

/// What `statfs` tells, beside what the mount knows itself. In units of `blockSize`.
public struct VolumeStatistics: BitwiseCopyable, Sendable {
    public var blockSize: UInt64
    public var transferSize: UInt64
    public var blocks: UInt64
    public var free: UInt64
    /// For who is not the superuser. Negative when the reserve is in use.
    public var available: Int64
    public var nodes: UInt64
    public var freeNodes: Int64
    public init(blockSize: UInt64, transferSize: UInt64, blocks: UInt64, free: UInt64, available: Int64, nodes: UInt64,
                freeNodes: Int64) {
        self.blockSize = blockSize
        self.transferSize = transferSize
        self.blocks = blocks
        self.free = free
        self.available = available
        self.nodes = nodes
        self.freeNodes = freeNodes
    }
}

/// `pathconf`'s names that a filesystem answers. L6 has stock's numbers.
public enum PathLimit: Equatable, Sendable {
    case links, nameLength, fileSizeBits, symbolicLinkLength, minimumHole, timestampResolution
    case chownRestricted, noTruncation, synchronisedWrites, pipeBuffer, hiddenAndSystemFlags, noCache, macLabels
    /// Of a terminal's node only.
    case lineLength, inputLength, disabledCharacter
}

/// Who owns a vnode and what its mode allows, as `authorize` asks. It was read under the
/// vnode's lock, and is good as long as that is held.
public struct VnodeAttributes: FileObject {
    public let identity: UInt
    public let fileAttributes: FileAttributes
    init(identity: UInt, _ attributes: FileAttributes) {
        self.identity = identity
        fileAttributes = attributes
    }
    /// For a check of a token, which looks at nothing else.
    init(only identity: UInt) {
        self.init(identity: identity, FileAttributes(owner: 0, group: 0, mode: 0, isDirectory: false))
    }
}
