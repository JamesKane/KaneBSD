// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Vfs

/// Mounts a new, empty `tmpfs` on `directory`, or nowhere, as the root filesystem. The use of
/// the directory becomes the mount's, or ends here. `number` is stock's `f_fsid`.
public func mountTmpFs(
    _ options: Options, on directory: consuming Use<Vnode>?, number: UInt64, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    var directory: Use<Vnode>? = directory
    do throws(Errno) {
        let mount = try newMount(options, on: directory, number, &context)
        return try addMount(mount, on: directory.take(), &context)
    } catch {
        directory.take()?.end(&context)
        throw error
    }
}

private func newMount(
    _ options: Options, on directory: borrowing Use<Vnode>?, _ number: UInt64, _ context: inout Sleepable
) throws(Errno) -> Mount {
    var options = options
    // Stock's: what is not said of the root is as of the directory that it covers.
    switch directory {
    case .some(let covered):
        var found: FileStatus? = nil
        covered.object.withShared(&context) { locked, context in
            do throws(Refusal) { found = try locked.status(&context) } catch {}
        }
        if let found {
            if options.user == nil { options.user = found.owner }
            if options.group == nil { options.group = found.group }
            if options.mode == nil { options.mode = found.mode & 0o7777 }
        }
    case .none: break
    }
    let volume = TmpFs.Volume(options)
    try volume.makeRoot(options)
    guard let type = Ref(FileSystemType(TmpFs.self)) else { throw .ENOMEM }
    return try Mount(TmpFs.self, type, volume, number: number)
}

/// The most that a rename of this `tmpfs` had of its thread's stack, if its options asked
/// for that: for a test.
public func tmpFsDeepestRename(_ mount: borrowing Mount) -> Int { mount[volumeOf: TmpFs.self].deepestRename() }

/// The root directory of a `tmpfs`.
public func tmpFsRoot(_ mount: borrowing Mount, _ context: inout Sleepable) throws(Errno) -> Use<Vnode> {
    do throws(Refusal) {
        return try mount.vnode(TmpFs.rootNumber, .none, &context)
    } catch {
        if case .errno(let errno) = error { throw errno }
        throw .ENOMEM
    }
}

/// What `statfs` says of a `tmpfs`. The layer has no call for it yet.
public func tmpFsStatistics(_ mount: borrowing Mount, _ context: inout Sleepable) throws(Errno) -> VolumeStatistics {
    do throws(Refusal) {
        return try TmpFs.statistics(mount[volumeOf: TmpFs.self], &context)
    } catch {
        if case .errno(let errno) = error { throw errno }
        throw .ENOMEM
    }
}
