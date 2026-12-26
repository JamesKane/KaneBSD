// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

/// What a filesystem writes (docs/lld/vnode-layer.md). Only the layer calls these. It has
/// asked for permission before, and no vnode is dead: a dead one never gets here.
///
/// A name is never `.` or `..`, except in `lookup`, which is asked for `..` too. A filesystem
/// may lock other vnodes, make some, and look for some, by the rules of the design: one that
/// it waits for is a child of what is locked.
public protocol FileSystem: ContentKind {
    /// A mount's own state. It ends after `unmount`, when nobody has a vnode of it.
    associatedtype Volume: ~Copyable
    /// A vnode's.
    associatedtype Node: ~Copyable where Content == Node

    /// Stock's name of it, as `mount -t` says. No two filesystems have the same.
    static var name: StaticString { get }

    // MARK: Under the shared lock

    /// The number of the file with this name. `ENOENT`.
    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _: inout Sleepable) throws(Refusal) -> UInt64
    /// Owner, group and mode. From memory: every step of a walk asks.
    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes
    static func status(_ file: borrowing Locked<Self>, _: inout Sleepable) throws(Refusal) -> FileStatus
    /// The text of a symbolic link. Returns how many bytes.
    static func readLink(_ link: borrowing Locked<Self>, _ into: inout MutableRawSpan, _: inout Sleepable) throws(Refusal) -> Int
    /// From the entry that `cookie` names, 0 for the first, until `entries` is full. True at
    /// the end of the directory.
    static func readDirectory(_ directory: borrowing Locked<Self>, from cookie: UInt64, _ entries: inout DirectoryEntries,
                              _: inout Sleepable) throws(Refusal) -> Bool
    /// Less than there is room for only at the end of the file.
    static func read(_ file: borrowing Locked<Self>, at: UInt64, _ data: inout DataMover, _: inout Sleepable) throws(Refusal)
    static func limit(_ file: borrowing Locked<Self>, _ limit: PathLimit) throws(Refusal) -> Int64
    /// How the device that a node of kind *character device* stands for is opened. Nil:
    /// there is none, `ENXIO`.
    static func device(_ file: borrowing Locked<Self>) throws(Refusal) -> DeviceOpener?
    /// The memory object that has a regular file's bytes, which `execve` and `mmap` map. Nil:
    /// the filesystem has none. It stays as long as the vnode is in use.
    static func memory(_ file: borrowing Locked<Self>) throws(Refusal) -> Ref<MemoryObject>?

    // MARK: Under the exclusive lock, in the write section

    /// Where the name is, or where it would go. `ENOENT` if the directory is removed.
    static func find(_ directory: inout Locked<Self>, _ name: Name, for: Purpose, _: inout Sleepable) throws(Refusal) -> Found
    /// Makes a file, a directory, a fifo, a socket or a device's file, with its name. A
    /// directory has its `.` and `..`.
    static func create(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ new: NewNode,
                       _: inout Sleepable) throws(Refusal) -> Use<Vnode>
    static func makeLink(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ new: NewNode,
                         text: RawSpan, _: inout Sleepable) throws(Refusal) -> Use<Vnode>
    static func link(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ file: inout Locked<Self>,
                     _: inout Sleepable) throws(Refusal)
    static func remove(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ file: inout Locked<Self>,
                       _: inout Sleepable) throws(Refusal)
    /// `ENOTEMPTY` unless only `.` and `..` are in it.
    static func removeDirectory(_ parent: inout Locked<Self>, _ name: Name, at: consuming Place,
                                _ directory: inout Locked<Self>, _: inout Sleepable) throws(Refusal)
    /// The layer has seen to loops, kinds and mounts. The target, if there is one, goes;
    /// `ENOTEMPTY` as above.
    static func rename(_ nodes: inout RenameSet, _ from: Name, at source: consuming Place, _ to: Name,
                              at target: consuming Place, _: inout Sleepable) throws(Refusal)
    /// After each change of a directory, with only that locked.
    static func settle(_ directory: inout Locked<Self>, _: inout Sleepable) throws(Refusal)
    static func setStatus(_ file: inout Locked<Self>, _ change: StatusChange, _: inout Sleepable) throws(Refusal)
    /// It may write a part and throw nothing: then `data` has some left, and the layer asks
    /// again for the rest.
    static func write(_ file: inout Locked<Self>, at: UInt64, _ data: inout DataMover, _: inout Sleepable) throws(Refusal)
    static func truncate(_ file: inout Locked<Self>, to size: UInt64, _: inout Sleepable) throws(Refusal)
    /// `fsync`, or `fdatasync` if only the data matters.
    static func synchronise(_ file: inout Locked<Self>, dataOnly: Bool, _: inout Sleepable) throws(Refusal)

    // MARK: Life

    /// The node of a number that no vnode has. No lock is held but perhaps the parent's.
    static func node(_ mount: borrowing Mount, _ volume: borrowing Volume, _ id: UInt64, _: inout Sleepable)
        throws(Refusal) -> NewVnode<Node>
    /// Whether `lastUse` has work to do, if nobody used the file any more. The layer asks after
    /// each hold of the lock, so it is a look at the node and no more.
    static func needsLastUse(_ file: borrowing Locked<Self>) -> Bool
    /// Under the exclusive lock, in the second class of the write section. It may come more
    /// than once.
    static func lastUse(_ file: inout Locked<Self>, _: inout Sleepable) throws(Refusal) -> Fate
    /// Under the exclusive lock. What is still only in memory is written. It cannot refuse:
    /// an error is kept for the mount. The node ends after it.
    static func reclaim(_ file: inout Locked<Self>, _: inout Sleepable)
    /// For `lookAgain(first: .work)`, inside the write section and with no lock held.
    static func beforeRetry(_ mount: borrowing Mount, _ volume: borrowing Volume, _ work: Retry, _: inout Sleepable)

    // MARK: The whole mount

    /// The number of its root directory.
    static func root(_ volume: borrowing Volume) -> UInt64
    static func statistics(_ volume: borrowing Volume, _: inout Sleepable) throws(Refusal) -> VolumeStatistics
    static func synchroniseAll(_ mount: borrowing Mount, _ volume: borrowing Volume, _: inout Sleepable) throws(Refusal)
    /// No vnode is left. It cannot refuse.
    static func unmount(_ volume: borrowing Volume, _: inout Sleepable)
}

/// What a vnode is made of.
public struct NewVnode<Node: ~Copyable>: ~Copyable {
    public let kind: VnodeKind
    private let node: Node
    public init(_ kind: VnodeKind, _ node: consuming Node) {
        self.kind = kind
        self.node = node
    }
    /// `ENOMEM`, and then the node has ended.
    consuming func erased() throws(Refusal) -> MadeVnode {
        let kind = kind
        do throws(Errno) { return MadeVnode(kind, try Erased(node)) } catch { throw .errno(error) }
    }
}

/// Stock's answers for what a filesystem leaves out.
extension FileSystem {
    public static func readLink(_ link: borrowing Locked<Self>, _ into: inout MutableRawSpan, _: inout Sleepable) throws(Refusal) -> Int {
        throw .errno(.EINVAL)
    }
    public static func limit(_ file: borrowing Locked<Self>, _ limit: PathLimit) throws(Refusal) -> Int64 {
        throw .errno(.EINVAL)
    }
    public static func device(_ file: borrowing Locked<Self>) throws(Refusal) -> DeviceOpener? { nil }
    public static func memory(_ file: borrowing Locked<Self>) throws(Refusal) -> Ref<MemoryObject>? { nil }
    public static func find(_ directory: inout Locked<Self>, _ name: Name, for: Purpose, _: inout Sleepable) throws(Refusal) -> Found {
        throw .errno(.EOPNOTSUPP)
    }
    public static func create(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ new: NewNode,
                              _: inout Sleepable) throws(Refusal) -> Use<Vnode> {
        throw .errno(.EOPNOTSUPP)
    }
    public static func makeLink(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ new: NewNode,
                                text: RawSpan, _: inout Sleepable) throws(Refusal) -> Use<Vnode> {
        throw .errno(.EOPNOTSUPP)
    }
    public static func link(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place, _ file: inout Locked<Self>,
                            _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func remove(_ directory: inout Locked<Self>, _ name: Name, at: consuming Place,
                              _ file: inout Locked<Self>, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func removeDirectory(_ parent: inout Locked<Self>, _ name: Name, at: consuming Place,
                                       _ directory: inout Locked<Self>, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func rename(_ nodes: inout RenameSet, _ from: Name, at source: consuming Place, _ to: Name,
                              at target: consuming Place, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func settle(_ directory: inout Locked<Self>, _: inout Sleepable) throws(Refusal) {}
    public static func setStatus(_ file: inout Locked<Self>, _ change: StatusChange, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func write(_ file: inout Locked<Self>, at: UInt64, _ data: inout DataMover, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func truncate(_ file: inout Locked<Self>, to size: UInt64, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EOPNOTSUPP)
    }
    public static func synchronise(_ file: inout Locked<Self>, dataOnly: Bool, _: inout Sleepable) throws(Refusal) {}
    public static func needsLastUse(_ file: borrowing Locked<Self>) -> Bool { false }
    public static func lastUse(_ file: inout Locked<Self>, _: inout Sleepable) throws(Refusal) -> Fate { .keep }
    public static func reclaim(_ file: inout Locked<Self>, _: inout Sleepable) {}
    public static func beforeRetry(_ mount: borrowing Mount, _ volume: borrowing Volume, _ work: Retry, _: inout Sleepable) {}
    public static func synchroniseAll(_ mount: borrowing Mount, _ volume: borrowing Volume, _: inout Sleepable) throws(Refusal) {}
}
