// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

/// A filesystem at work. A vnode has a `Ref` to it.
public struct Mount: Counted, ~Copyable {
    public let references = RefCount()
    public let type: Ref<FileSystemType>
    /// Stock's `f_fsid`, and `st_dev` of all its files.
    public let number: UInt64
    /// The filesystem's own state.
    private let volume: Erased

    /// `ENOMEM`. `F` is what `type` was made of.
    public init<F: FileSystem>(
        _: F.Type, _ type: consuming Ref<FileSystemType>, _ volume: consuming F.Volume, number: UInt64
    ) throws(Errno) {
        self.volume = try Erased(volume)
        self.type = type
        self.number = number
    }

    /// The filesystem's own state. A panic for another filesystem's.
    public subscript<F: FileSystem>(volumeOf _: F.Type) -> F.Volume {
        borrow { volume[as: F.Volume.self] }
    }
}

/// How a vnode is asked for by its number.
public struct FindOptions: BitFlags {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// `EWOULDBLOCK` instead of waiting while somebody makes or reclaims it. For who has
    /// something else locked than its parent.
    public static var doNotWait: FindOptions { FindOptions(rawValue: 1) }
    /// Also during a forced unmount, which waits for the caller to finish.
    public static var neededToFinish: FindOptions { FindOptions(rawValue: 2) }
}

// For the layer and for filesystems. The job "Life and mounts" writes these.
extension Mount {
    /// The vnode of a number, made by the filesystem's `node` if there is none. `EBUSY`
    /// during a forced unmount.
    public borrowing func vnode(_ id: UInt64, _ options: FindOptions = .none, _ context: inout Sleepable) throws(Refusal)
        -> Use<Vnode> { panic("Mount.vnode is not built") }

    /// A vnode for a new file, whose node the filesystem has made. Nobody finds it before
    /// `body`, which has it locked, has returned. If that throws, it is thrown away.
    public borrowing func make<F: FileSystem>(
        _: F.Type, _ id: UInt64, _ new: consuming NewVnode<F.Node>, _ context: inout Sleepable,
        _ body: (inout Locked<F>, inout Sleepable) throws(Refusal) -> Void
    ) throws(Refusal) -> Use<Vnode> { panic("Mount.make is not built") }

    /// Lends each vnode in turn. Those that come or go meanwhile may be missed.
    public borrowing func forEachVnode<E: Error>(
        _ context: inout Sleepable, _ body: (borrowing Use<Vnode>, inout Sleepable) throws(E) -> Void
    ) throws(E) { panic("Mount.forEachVnode is not built") }

    /// In the write section, which every change enters before it locks a vnode. Entering
    /// waits while the mount is suspended, and that wait ends only for `end`.
    public borrowing func withWrites<R: ~Copyable>(
        _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R { panic("Mount.withWrites is not built") }
}
