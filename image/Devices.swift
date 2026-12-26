// SPDX-License-Identifier: BSD-2-Clause
import Core
import DevFs
import KernelFoundation
import Terminal
import TmpFs
import Vfs

// The devices, at boot: `devfs`, the console's terminal, and the mount on `/dev`, when the
// root has that directory.

/// Stock's `f_fsid`s are the kernel's to choose: the root's is 1.
private var devicesNumber: UInt64 { 2 }

@inline(never) private func mount(over directory: consuming Use<Vnode>, _ context: inout Sleepable) {
    do throws(Errno) {
        _ = try mountDevfs(on: directory, number: devicesNumber, &context)
        log("  devfs on /dev")
    } catch {
        log("  devices: FAILED to mount on /dev, error \(error.rawValue)")
    }
}

/// Returns the console's terminal, if it has started.
@inline(never) func startDevices(_ root: borrowing Ref<Mount>?, _ context: inout Sleepable) -> Ref<Tty>? {
    var console: Ref<Tty>? = nil
    do throws(Errno) {
        try startDevfs(&context)
        try startTerminals()
        console = try startConsoleTerminal(&context)
    } catch {
        log("  devices: FAILED, error \(error.rawValue)")
    }
    switch root {
    case .some(let root): mountDevices(root, &context)
    case .none: break
    }
    return console
}

@inline(never) private func mountDevices(_ root: borrowing Ref<Mount>, _ context: inout Sleepable) {
    do throws(Errno) {
        let top = try tmpFsRoot(root.object, &context)
        let files = try newDescriptorTable()
        let caller: FileCaller
        do throws(Errno) {
            caller = try rootCaller(top, files)
        } catch {
            top.end(&context)
            throw error
        }
        top.end(&context)
        do throws(Failure) {
            let path: StaticString = "/dev"
            let directory = try walk(from: nil, path.bytes, .directory, caller, &context)
            mount(over: directory, &context)
        } catch {
            // A root without the directory has no `/dev`.
            if case .errno(.ENOENT) = error {
                log("  devices: the root has no /dev")
            } else {
                log("  devices: FAILED to mount on /dev")
            }
        }
    } catch {
        log("  devices: FAILED, error \(error.rawValue)")
    }
    finishDropped(&context)
}
