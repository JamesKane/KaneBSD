// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Security
import TmpFs
import Vfs

// The root filesystem, at boot (docs/lld/vnode-layer.md, Mounts). The loader preloads the
// archive that it is made of, when `loader.conf` says
//
//   root_archive_load="YES"
//   root_archive_name="/boot/root.tar"
//   root_archive_type="root_archive"

/// Stock's `f_fsid` of the root. Every mount has its own.
private var rootNumber: UInt64 { 1 }

private var archiveType: StaticString { "root_archive" }

/// What a process of root's has whose root and current directory is `top`, with the table
/// of descriptors `files`.
func rootCaller(_ top: borrowing Use<Vnode>, _ files: borrowing Use<DescriptorTable>) throws(Errno) -> FileCaller {
    guard let credential = Ref(Credential.root()),
          let limits = Ref(Limits { _ in Limits.Limit(current: Limits.Limit.none, maximum: Limits.Limit.none) }),
          let directories = Ref(Directories(root: top.share(), current: top.share(), creationMask: 0))
    else { throw .ENOMEM }
    return FileCaller(credential, limits, files.share(), Use(new: directories))
}

/// A table of descriptors, whose end is not built: one use of it is kept for good.
func keptDescriptorTable() throws(Errno) -> Use<DescriptorTable> {
    guard let table = Ref(try DescriptorTable()) else { throw .ENOMEM }
    let files = Use(new: table)
    _ = files.share().leak()
    return files
}

/// Mounts the root and unpacks the archive into it. Nil when the loader preloaded none, or
/// there is no root: the log says which.
@inline(never) func startRoot(
    _ loader: borrowing LoaderMetadata, _ handoff: Handoff, _ context: inout Sleepable
) -> Ref<Mount>? {
    let file = loader.preloaded(archiveType, handoff)
    if file.bytes.byteCount == 0 {
        log("  root: the loader preloaded no archive")
        return nil
    }
    do throws(RootError) {
        let settings = try RootSettings(
            mountfrom: loader.setting("vfs.root.mountfrom"), options: loader.setting("vfs.root.mountfrom.options"))
        let mount: Ref<Mount>
        do throws(Errno) {
            mount = try mountTmpFs(settings.options, on: nil, number: rootNumber, &context)
        } catch {
            throw .mount(error)
        }
        try fill(mount, file.bytes, &context)
        if settings.isReadOnly {
            do throws(Errno) { try remountMount(mount, isReadOnly: true, &context) } catch { throw .mount(error) }
        }
        log("  root: a tmpfs, from an archive of \(file.bytes.byteCount >> 10) KiB")
        return mount
    } catch {
        report(error)
        return nil
    }
}

@inline(never) private func fill(_ mount: borrowing Ref<Mount>, _ archive: RawSpan, _ context: inout Sleepable)
    throws(RootError) {
    do throws(Errno) {
        let top = try tmpFsRoot(mount.object, &context)
        let caller: FileCaller
        do throws(Errno) {
            caller = try rootCaller(top, try keptDescriptorTable())
        } catch {
            top.end(&context)
            throw error
        }
        top.end(&context)
        do throws(RootError) {
            try unpack(archive, as: caller, &context)
        } catch {
            report(error)
        }
    } catch {
        throw .mount(error)
    }
    // The caller's directories are dropped, and end on the ender.
    finishDropped(&context)
}

private func report(_ error: RootError) {
    switch error {
    case .noFilesystem: log("  root: FAILED: vfs.root.mountfrom names no filesystem that is here")
    case .mount(let errno): log("  root: FAILED: it cannot be mounted, error \(errno.rawValue)")
    case .archive: log("  root: FAILED: the archive is damaged")
    case .entry(let number, let errno): log("  root: FAILED: entry \(number) of the archive, error \(errno.rawValue)")
    }
}

/// Gives the archive's memory back, once nothing reads it any more. Its whole pages only:
/// what is around it may be in use.
func releaseRootArchive(_ loader: borrowing LoaderMetadata, _ handoff: Handoff) {
    let file = loader.preloaded(archiveType, handoff)
    let page: UInt64 = 4096
    let start = (file.physical.rawValue + page - 1) & ~(page - 1)
    let end = (file.physical.rawValue + UInt64(file.bytes.byteCount)) & ~(page - 1)
    if file.bytes.byteCount == 0 || end <= start { return }
    giveReservedFrames(from: Address(start), count: Int((end - start) / page))
    log("  root: \((end - start) >> 10) KiB of the archive given back")
}
