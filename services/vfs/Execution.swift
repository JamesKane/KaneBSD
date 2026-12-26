// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// A file as `execve` needs it: whether it may run, its bytes, and the memory object that its
// segments are mapped from (docs/lld/process-lifecycle.md, Execve).

/// A vnode that somebody runs: in use, and counted among those who run it, so nobody opens it
/// for writing meanwhile (`ETXTBSY`). Whoever runs it holds one of these for that long.
public struct RunningFile: ~Copyable {
    private let vnode: Use<Vnode>

    /// `ETXTBSY` while somebody has it open for writing, and then the use has ended. For a
    /// file that is run already it cannot fail: `fork` counts its child so.
    public static func start(_ vnode: consuming Use<Vnode>, _ context: inout Sleepable) throws(Errno) -> RunningFile {
        do throws(Errno) {
            try vnode.object.addRunner(&context)
        } catch {
            vnode.end(&context)
            throw error
        }
        return RunningFile(vnode: vnode)
    }

    private init(vnode: consuming Use<Vnode>) { self.vnode = vnode }

    /// Another use of the vnode, which `start` makes into another runner. It takes no lock.
    public borrowing func shareVnode() -> Use<Vnode> { vnode.share() }

    public consuming func end(_ context: inout Sleepable) {
        vnode.object.removeRunner(&context)
        vnode.end(&context)
    }
}

/// A file that has passed stock's `exec_check_permissions`.
public struct Executable: ~Copyable {
    public let file: RunningFile
    public let size: UInt64
    /// For the set-ID bits.
    public let attributes: FileAttributes

    /// The file alone, for whoever goes on to run it.
    public consuming func running() -> RunningFile { file }

    public consuming func end(_ context: inout Sleepable) {
        let file = self.file
        file.end(&context)
    }

    /// The bytes from `offset` on, fewer than there is room for at the file's end. Returns
    /// how many.
    @inline(never) public borrowing func read(
        at offset: UInt64, into bytes: inout MutableRawSpan, _ context: inout Sleepable
    ) throws(Failure) -> Int {
        let vnode = file.shareVnode()
        var data = DataMover(&bytes)
        do throws(Failure) {
            try readAll(vnode, offset, &data, &context)
        } catch {
            vnode.end(&context)
            throw error
        }
        vnode.end(&context)
        return data.moved
    }

    /// A use of the file's memory object, which its mappings take uses of. `ENOEXEC` for a
    /// filesystem that has none.
    @inline(never) public borrowing func memory(_ context: inout Sleepable) throws(Failure) -> Use<MemoryObject> {
        let vnode = file.shareVnode()
        var found: Ref<MemoryObject>? = nil
        do throws(Failure) {
            found = try retrying(&context) { (context) throws(Refusal) -> Ref<MemoryObject>? in
                try vnode.object.withShared(&context) { (locked, _) throws(Refusal) in try locked.memory() }
            }
        } catch {
            vnode.end(&context)
            throw error
        }
        vnode.end(&context)
        guard let object = found.take() else { throw .errno(.ENOEXEC) }
        var use: Use<MemoryObject>? = nil
        object.object.withLock(&context) { _, spinning in use = Use(adding: object, &spinning) }
        return use.take()!
    }
}

private func readAll(
    _ vnode: borrowing Use<Vnode>, _ offset: UInt64, _ data: inout DataMover, _ context: inout Sleepable
) throws(Failure) {
    var again = true
    while again {
        do throws(Refusal) {
            try readOnce(vnode, offset, &data, &context)
            again = false
        } catch {
            if case .errno(let errno) = error { throw .errno(errno) }
            vnode.object.mount.object.prepareRetry(error, &context)
            try lookAtSignals(&context)
        }
    }
}

@inline(never) private func readOnce(
    _ vnode: borrowing Use<Vnode>, _ offset: UInt64, _ data: inout DataMover, _ context: inout Sleepable
) throws(Refusal) {
    try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
        try locked.read(at: offset + UInt64(data.moved), &data, &context)
    }
}

/// Stock's `exec_check_permissions`, and `VOP_SET_TEXT`: `EACCES` for what is no regular
/// file or has no execute bit at all, which the superuser needs too, `ENOEXEC` for an empty
/// one, `ETXTBSY` for one that is open for writing. The use is taken over.
@inline(never) public func openForExecution(
    _ vnode: consuming Use<Vnode>, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Executable {
    var size: UInt64 = 0
    var attributes = FileAttributes(owner: 0, group: 0, mode: 0, isDirectory: false)
    do throws(Failure) {
        let kind = vnode.object.kind
        try retrying(&context) { (context) throws(Refusal) in
            try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
                let found = try locked.attributes()
                attributes = found.fileAttributes
                if kind != .file || attributes.mode & 0o111 == 0 { throw .errno(.EACCES) }
                size = try locked.status(&context).size
                if size == 0 { throw .errno(.ENOEXEC) }
                _ = try refusing { () throws(Errno) in
                    try authorize(.access(.execute), caller.credential.object, on: found)
                }
            }
        }
    } catch {
        vnode.end(&context)
        throw error
    }
    do throws(Errno) {
        let file = try RunningFile.start(vnode, &context)
        return Executable(file: file, size: size, attributes: attributes)
    } catch {
        throw .errno(error)
    }
}
