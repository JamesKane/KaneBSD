// SPDX-License-Identifier: BSD-2-Clause
import ABI
import CFreeBSD
import KernelFoundation
import Security

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

/// Stands for a vnode until there are any.
private struct Node: FileObject, ~Copyable {
    let identity: UInt
    let fileAttributes: FileAttributes
}

func testSecurity() {
    testLimits()
    testCapabilityRights()
    testCredentials()
}

private func testLimits() {
    typealias Kind = Limits.Kind
    // Against FreeBSD's own header.
    let numbers = Kind.count == Int(RLIM_NLIMITS) && Kind.fileSize.rawValue == Int(RLIMIT_FSIZE)
        && Kind.processes.rawValue == Int(RLIMIT_NPROC) && Kind.openFiles.rawValue == Int(RLIMIT_NOFILE)
        && Kind.addressSpace.rawValue == Int(RLIMIT_AS) && Kind.virtualMachines.rawValue == Int(RLIMIT_VMM)
        && Kind.data.rawValue == Int(RLIMIT_DATA) && Kind.stack.rawValue == Int(RLIMIT_STACK)
    guard let limits = Ref(Limits { Limits.Limit(current: UInt64($0.rawValue), maximum: Limits.Limit.none) }),
          let root = Ref(Credential.root()) else { return report("credentials and limits", false) }
    var isRight = root.object.user == 0 && !root.object.isInCapabilityMode
    for number in 0..<Kind.count {
        guard let kind = Kind(rawValue: number) else { return report("credentials and limits", false) }
        isRight = isRight && limits.object[kind] == Limits.Limit(current: UInt64(kind.rawValue), maximum: UInt64(Int64.max))
    }
    let ceilings = Limits.Ceilings(data: 1, stack: 1, openFiles: 5, processes: 1)
    let wanted = Limits.Limit(current: 9, maximum: 9)
    do throws(Errno) {
        let changed = try limits.object.setting(.openFiles, to: wanted, by: root.object, ceilings: ceilings)
        isRight = isRight && changed[.openFiles] == Limits.Limit(current: 5, maximum: 5)
            && changed[.core] == limits.object[.core]
    } catch {
        isRight = false
    }
    report("credentials and limits", numbers && isRight)
}

private func testCapabilityRights() {
    var isRight = true
    // Stock writes a right as one number: the mark of its word, and its bits.
    func same(_ rights: CapabilityRights, _ constant: UInt64) {
        let isSecond = constant & (1 << 58) != 0
        let expected = CapabilityRights(
            first: isSecond ? CapabilityRights.none.first : constant,
            second: isSecond ? constant : CapabilityRights.none.second)
        isRight = isRight && rights == expected
    }
    same(.CAP_READ, CapsicumRight.CAP_READ)
    same(.CAP_WRITE, CapsicumRight.CAP_WRITE)
    same(.CAP_SEEK_TELL, CapsicumRight.CAP_SEEK_TELL)
    same(.CAP_SEEK, CapsicumRight.CAP_SEEK)
    same(.CAP_PREAD, CapsicumRight.CAP_PREAD)
    same(.CAP_PWRITE, CapsicumRight.CAP_PWRITE)
    same(.CAP_MMAP, CapsicumRight.CAP_MMAP)
    same(.CAP_MMAP_R, CapsicumRight.CAP_MMAP_R)
    same(.CAP_MMAP_W, CapsicumRight.CAP_MMAP_W)
    same(.CAP_MMAP_X, CapsicumRight.CAP_MMAP_X)
    same(.CAP_MMAP_RW, CapsicumRight.CAP_MMAP_RW)
    same(.CAP_MMAP_RX, CapsicumRight.CAP_MMAP_RX)
    same(.CAP_MMAP_WX, CapsicumRight.CAP_MMAP_WX)
    same(.CAP_MMAP_RWX, CapsicumRight.CAP_MMAP_RWX)
    same(.CAP_CREATE, CapsicumRight.CAP_CREATE)
    same(.CAP_FEXECVE, CapsicumRight.CAP_FEXECVE)
    same(.CAP_FSYNC, CapsicumRight.CAP_FSYNC)
    same(.CAP_FTRUNCATE, CapsicumRight.CAP_FTRUNCATE)
    same(.CAP_LOOKUP, CapsicumRight.CAP_LOOKUP)
    same(.CAP_FCHDIR, CapsicumRight.CAP_FCHDIR)
    same(.CAP_FCHFLAGS, CapsicumRight.CAP_FCHFLAGS)
    same(.CAP_CHFLAGSAT, CapsicumRight.CAP_CHFLAGSAT)
    same(.CAP_FCHMOD, CapsicumRight.CAP_FCHMOD)
    same(.CAP_FCHMODAT, CapsicumRight.CAP_FCHMODAT)
    same(.CAP_FCHOWN, CapsicumRight.CAP_FCHOWN)
    same(.CAP_FCHOWNAT, CapsicumRight.CAP_FCHOWNAT)
    same(.CAP_FCNTL, CapsicumRight.CAP_FCNTL)
    same(.CAP_FLOCK, CapsicumRight.CAP_FLOCK)
    same(.CAP_FPATHCONF, CapsicumRight.CAP_FPATHCONF)
    same(.CAP_FSCK, CapsicumRight.CAP_FSCK)
    same(.CAP_FSTAT, CapsicumRight.CAP_FSTAT)
    same(.CAP_FSTATAT, CapsicumRight.CAP_FSTATAT)
    same(.CAP_FSTATFS, CapsicumRight.CAP_FSTATFS)
    same(.CAP_FUTIMES, CapsicumRight.CAP_FUTIMES)
    same(.CAP_FUTIMESAT, CapsicumRight.CAP_FUTIMESAT)
    same(.CAP_LINKAT_TARGET, CapsicumRight.CAP_LINKAT_TARGET)
    same(.CAP_MKDIRAT, CapsicumRight.CAP_MKDIRAT)
    same(.CAP_MKFIFOAT, CapsicumRight.CAP_MKFIFOAT)
    same(.CAP_MKNODAT, CapsicumRight.CAP_MKNODAT)
    same(.CAP_RENAMEAT_SOURCE, CapsicumRight.CAP_RENAMEAT_SOURCE)
    same(.CAP_SYMLINKAT, CapsicumRight.CAP_SYMLINKAT)
    same(.CAP_UNLINKAT, CapsicumRight.CAP_UNLINKAT)
    same(.CAP_ACCEPT, CapsicumRight.CAP_ACCEPT)
    same(.CAP_BIND, CapsicumRight.CAP_BIND)
    same(.CAP_CONNECT, CapsicumRight.CAP_CONNECT)
    same(.CAP_GETPEERNAME, CapsicumRight.CAP_GETPEERNAME)
    same(.CAP_GETSOCKNAME, CapsicumRight.CAP_GETSOCKNAME)
    same(.CAP_GETSOCKOPT, CapsicumRight.CAP_GETSOCKOPT)
    same(.CAP_LISTEN, CapsicumRight.CAP_LISTEN)
    same(.CAP_PEELOFF, CapsicumRight.CAP_PEELOFF)
    same(.CAP_RECV, CapsicumRight.CAP_RECV)
    same(.CAP_SEND, CapsicumRight.CAP_SEND)
    same(.CAP_SETSOCKOPT, CapsicumRight.CAP_SETSOCKOPT)
    same(.CAP_SHUTDOWN, CapsicumRight.CAP_SHUTDOWN)
    same(.CAP_BINDAT, CapsicumRight.CAP_BINDAT)
    same(.CAP_CONNECTAT, CapsicumRight.CAP_CONNECTAT)
    same(.CAP_LINKAT_SOURCE, CapsicumRight.CAP_LINKAT_SOURCE)
    same(.CAP_RENAMEAT_TARGET, CapsicumRight.CAP_RENAMEAT_TARGET)
    same(.CAP_FCHROOT, CapsicumRight.CAP_FCHROOT)
    same(.CAP_SOCK_CLIENT, CapsicumRight.CAP_SOCK_CLIENT)
    same(.CAP_SOCK_SERVER, CapsicumRight.CAP_SOCK_SERVER)
    same(.CAP_MAC_GET, CapsicumRight.CAP_MAC_GET)
    same(.CAP_MAC_SET, CapsicumRight.CAP_MAC_SET)
    same(.CAP_SEM_GETVALUE, CapsicumRight.CAP_SEM_GETVALUE)
    same(.CAP_SEM_POST, CapsicumRight.CAP_SEM_POST)
    same(.CAP_SEM_WAIT, CapsicumRight.CAP_SEM_WAIT)
    same(.CAP_EVENT, CapsicumRight.CAP_EVENT)
    same(.CAP_KQUEUE_EVENT, CapsicumRight.CAP_KQUEUE_EVENT)
    same(.CAP_IOCTL, CapsicumRight.CAP_IOCTL)
    same(.CAP_TTYHOOK, CapsicumRight.CAP_TTYHOOK)
    same(.CAP_PDGETPID, CapsicumRight.CAP_PDGETPID)
    same(.CAP_PDWAIT, CapsicumRight.CAP_PDWAIT)
    same(.CAP_PDKILL, CapsicumRight.CAP_PDKILL)
    same(.CAP_EXTATTR_DELETE, CapsicumRight.CAP_EXTATTR_DELETE)
    same(.CAP_EXTATTR_GET, CapsicumRight.CAP_EXTATTR_GET)
    same(.CAP_EXTATTR_LIST, CapsicumRight.CAP_EXTATTR_LIST)
    same(.CAP_EXTATTR_SET, CapsicumRight.CAP_EXTATTR_SET)
    same(.CAP_ACL_CHECK, CapsicumRight.CAP_ACL_CHECK)
    same(.CAP_ACL_DELETE, CapsicumRight.CAP_ACL_DELETE)
    same(.CAP_ACL_GET, CapsicumRight.CAP_ACL_GET)
    same(.CAP_ACL_SET, CapsicumRight.CAP_ACL_SET)
    same(.CAP_KQUEUE_CHANGE, CapsicumRight.CAP_KQUEUE_CHANGE)
    same(.CAP_KQUEUE, CapsicumRight.CAP_KQUEUE)
    same(.CAP_INOTIFY_ADD, CapsicumRight.CAP_INOTIFY_ADD)
    same(.CAP_INOTIFY_RM, CapsicumRight.CAP_INOTIFY_RM)
    same(.CAP_PDDUPFD, CapsicumRight.CAP_PDDUPFD)
    same(.CAP_PTRACE, CapsicumRight.CAP_PTRACE)
    same(.CAP_POLL_EVENT, CapsicumRight.CAP_POLL_EVENT)
    let all = CapabilityRights(first: CapsicumRight.CAP_ALL0, second: CapsicumRight.CAP_ALL1)
    isRight = isRight && CapabilityRights.all == all
    report("capability rights", isRight)
}

/// The numbers of the header, and groups and a token with the kernel's own memory.
private func testCredentials() {
    var isRight = Credential.maximumGroups == Int(NGROUPS_MAX)
        && AccessMode.read.rawValue == UInt32(S_IRUSR) && AccessMode.write.rawValue == UInt32(S_IWUSR)
        && AccessMode.execute.rawValue == UInt32(S_IXUSR)
    let wanted: InlineArray<4, UInt32> = [40, 7, 40, 9]
    do throws(Errno) {
        let root = Credential.root()
        let grouped = try root.settingSupplementaryGroups(wanted.span)
        let user = try grouped.settingUser(1000)
        isRight = isRight && user.supplementaryGroupCount == 3 && user.isMember(of: 9) && !user.isMember(of: 8)
            && user.user == 1000 && user.realUser == 1000
        let node = Node(
            identity: 64, fileAttributes: FileAttributes(owner: 0, group: 40, mode: 0o750, isDirectory: true))
        let token = try authorize(.search(), user, on: node)
        isRight = isRight && token.isFor(node)
        do throws(Errno) {
            _ = try authorize(.access(.write), user, on: node)
            isRight = false
        } catch {
            isRight = isRight && error == .EACCES
        }
    } catch {
        isRight = false
    }
    report("permission", isRight)
}
