// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// The switches of stock's that change who has a privilege. They are fixed at stock's defaults
/// until there are sysctls.
struct PrivilegePolicy: BitwiseCopyable {
    /// `security.bsd.suser_enabled`: user 0 is the superuser.
    var superuser = true
    /// `security.bsd.unprivileged_mlock`.
    var unprivilegedMemoryLock = true
    /// `security.bsd.unprivileged_read_msgbuf`.
    var unprivilegedMessageBuffer = true
    /// `security.bsd.unprivileged_proc_debug`.
    var unprivilegedDebug = true
}

extension Credential {
    /// Stock's `priv_check_cred` for a credential that is in no jail: `EPERM` when it has not
    /// the privilege. Jails and MAC policies will take away and give here.
    public func check(_ privilege: Privilege) throws(Errno) {
        try check(privilege, policy: PrivilegePolicy())
    }

    public func mayUse(_ privilege: Privilege) -> Bool { isGranted(privilege, policy: PrivilegePolicy()) }

    func check(_ privilege: Privilege, policy: PrivilegePolicy) throws(Errno) {
        if !isGranted(privilege, policy: policy) { throw .EPERM }
    }

    private func isGranted(_ privilege: Privilege, policy: PrivilegePolicy) -> Bool {
        switch privilege {
        // These two have rules of their own, and nothing below is asked for them.
        case .PRIV_VFS_LOOKUP, .PRIV_VFS_GENERATION:
            return policy.superuser && user == 0
        // Everybody's.
        case .PRIV_VM_MLOCK, .PRIV_VM_MUNLOCK:
            if policy.unprivilegedMemoryLock { return true }
        case .PRIV_MSGBUF:
            if policy.unprivilegedMessageBuffer { return true }
        // Whoever has /dev/kmem open may read it, and whoever may debug a process may write it.
        case .PRIV_KMEM_READ, .PRIV_PROC_MEM_WRITE:
            return true
        case .PRIV_DEBUG_UNPRIV:
            if policy.unprivilegedDebug { return true }
        default:
            break
        }
        if !policy.superuser { return false }
        switch privilege {
        // By who started the process: a set-user-ID program does not get past the limits of
        // whoever runs it.
        case .PRIV_MAXFILES, .PRIV_MAXPROC, .PRIV_PROC_LIMIT:
            return realUser == 0
        default:
            return user == 0
        }
    }
}
