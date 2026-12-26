// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes

/// Step 7: the type of each call. The `switch` has no `default`, so a new entry in FreeBSD's
/// table does not compile until somebody has decided. Its last case is the list `notBuilt`:
/// whoever builds a call moves its name from there to a line of its own.
func perform(
    _ call: Syscall?, _ words: borrowing SyscallWords, _ caller: inout Caller, _ context: inout Sleepable
) -> Done {
    // A number that is in no table of ours: unknown, obsolete, or left out by decision.
    guard let call else { return noSuchCall(caller, &context) }
    return switch call {
    case .getpid: run(Getpid.self, words, &caller, &context)
    case .getppid: run(Getppid.self, words, &caller, &context)
    case .getuid: run(Getuid.self, words, &caller, &context)
    case .geteuid: run(Geteuid.self, words, &caller, &context)
    case .getgid: run(Getgid.self, words, &caller, &context)
    case .getegid: run(Getegid.self, words, &caller, &context)
    case .issetugid: run(Issetugid.self, words, &caller, &context)
    case .thr_self: run(ThrSelf.self, words, &caller, &context)
    case ._exit: run(Exit.self, words, &caller, &context)
    case .thr_exit: run(ThrExit.self, words, &caller, &context)
    case .sched_yield: run(SchedYield.self, words, &caller, &context)
    case .cap_enter: run(CapEnter.self, words, &caller, &context)
    case .cap_getmode: run(CapGetmode.self, words, &caller, &context)
    case .umask: run(Umask.self, words, &caller, &context)
    case .close: run(Close.self, words, &caller, &context)
    case .dup: run(Dup.self, words, &caller, &context)
    case .dup2: run(Dup2.self, words, &caller, &context)
    case .read: run(Read.self, words, &caller, &context)
    case .write: run(Write.self, words, &caller, &context)
    case .readv: run(Readv.self, words, &caller, &context)
    case .writev: run(Writev.self, words, &caller, &context)
    // MARK: notBuilt
    case .fork, .open, .wait4, .link, .unlink, .chdir, .fchdir, .chmod, .chown, .break, .mount, .unmount,
         .setuid, .ptrace, .recvmsg, .sendmsg, .recvfrom, .accept, .getpeername, .getsockname, .access,
         .chflags, .fchflags, .sync, .kill, .profil, .ktrace, .getlogin, .setlogin, .acct, .sigaltstack,
         .ioctl, .reboot, .revoke, .symlink, .readlink, .execve, .chroot, .msync, .vfork, .munmap, .mprotect,
         .madvise, .mincore, .freebsd14_getgroups, .freebsd14_setgroups, .getpgrp, .setpgid, .setitimer,
         .swapon, .getitimer, .getdtablesize, .fcntl, .select, .fsync, .setpriority, .socket, .connect,
         .getpriority, .bind, .setsockopt, .listen, .gettimeofday, .getrusage, .getsockopt, .settimeofday,
         .fchown, .fchmod, .setreuid, .setregid, .rename, .flock, .mkfifo, .sendto, .shutdown, .socketpair,
         .mkdir, .rmdir, .utimes, .adjtime, .setsid, .quotactl, .nlm_syscall, .nfssvc, .lgetfh, .getfh,
         .sysarch, .rtprio, .semsys, .msgsys, .shmsys, .setfib, .ntp_adjtime, .setgid, .setegid, .seteuid,
         .pathconf, .fpathconf, .getrlimit, .setrlimit, .__sysctl, .mlock, .munlock, .undelete, .futimes,
         .getpgid, .poll, .semget, .semop, .msgget, .msgsnd, .msgrcv, .shmat, .shmdt, .shmget, .clock_gettime,
         .clock_settime, .clock_getres, .ktimer_create, .ktimer_delete, .ktimer_settime, .ktimer_gettime,
         .ktimer_getoverrun, .nanosleep, .ffclock_getcounter, .ffclock_setestimate, .ffclock_getestimate,
         .clock_nanosleep, .clock_getcpuclockid2, .ntp_gettime, .minherit, .rfork, .lchown, .aio_read,
         .aio_write, .lio_listio, .lchmod, .lutimes, .preadv, .pwritev, .fhopen, .modnext, .modstat,
         .modfnext, .modfind, .kldload, .kldunload, .kldfind, .kldnext, .kldstat, .kldfirstmod, .getsid,
         .setresuid, .setresgid, .aio_return, .aio_suspend, .aio_cancel, .aio_error, .yield, .mlockall,
         .munlockall, .__getcwd, .sched_setparam, .sched_getparam, .sched_setscheduler, .sched_getscheduler,
         .sched_get_priority_max, .sched_get_priority_min, .sched_rr_get_interval, .utrace, .kldsym, .jail,
         .nnpfs_syscall, .sigprocmask, .sigsuspend, .sigpending, .sigtimedwait, .sigwaitinfo, .__acl_get_file,
         .__acl_set_file, .__acl_get_fd, .__acl_set_fd, .__acl_delete_file, .__acl_delete_fd,
         .__acl_aclcheck_file, .__acl_aclcheck_fd, .extattrctl, .extattr_set_file, .extattr_get_file,
         .extattr_delete_file, .aio_waitcomplete, .getresuid, .getresgid, .kqueue, .extattr_set_fd,
         .extattr_get_fd, .extattr_delete_fd, .__setugid, .eaccess, .afs3_syscall, .nmount, .__mac_get_proc,
         .__mac_set_proc, .__mac_get_fd, .__mac_get_file, .__mac_set_fd, .__mac_set_file, .kenv, .lchflags,
         .uuidgen, .sendfile, .mac_syscall, .ksem_close, .ksem_post, .ksem_wait, .ksem_trywait, .ksem_init,
         .ksem_open, .ksem_unlink, .ksem_getvalue, .ksem_destroy, .__mac_get_pid, .__mac_get_link,
         .__mac_set_link, .extattr_set_link, .extattr_get_link, .extattr_delete_link, .__mac_execve,
         .sigaction, .sigreturn, .getcontext, .setcontext, .swapcontext, .__acl_get_link, .__acl_set_link,
         .__acl_delete_link, .__acl_aclcheck_link, .sigwait, .thr_create, .thr_kill, .jail_attach,
         .extattr_list_fd, .extattr_list_file, .extattr_list_link, .ksem_timedwait, .thr_suspend, .thr_wake,
         .kldunloadf, .audit, .auditon, .getauid, .setauid, .getaudit, .setaudit, .getaudit_addr,
         .setaudit_addr, .auditctl, ._umtx_op, .thr_new, .sigqueue, .kmq_open, .kmq_setattr,
         .kmq_timedreceive, .kmq_timedsend, .kmq_notify, .kmq_unlink, .abort2, .thr_set_name, .aio_fsync,
         .rtprio_thread, .sctp_peeloff, .sctp_generic_sendmsg, .sctp_generic_sendmsg_iov,
         .sctp_generic_recvmsg, .pread, .pwrite, .mmap, .lseek, .truncate, .ftruncate, .thr_kill2,
         .shm_unlink, .cpuset, .cpuset_setid, .cpuset_getid, .cpuset_getaffinity, .cpuset_setaffinity,
         .faccessat, .fchmodat, .fchownat, .fexecve, .futimesat, .linkat, .mkdirat, .mkfifoat, .openat,
         .readlinkat, .renameat, .symlinkat, .unlinkat, .posix_openpt, .jail_get, .jail_set, .jail_remove,
         .__semctl, .msgctl, .shmctl, .lpathconf, .__cap_rights_get, .pdfork, .pdkill, .pdgetpid, .pselect,
         .getloginclass, .setloginclass, .rctl_get_racct, .rctl_get_rules, .rctl_get_limits, .rctl_add_rule,
         .rctl_remove_rule, .posix_fallocate, .posix_fadvise, .wait6, .cap_rights_limit, .cap_ioctls_limit,
         .cap_ioctls_get, .cap_fcntls_limit, .cap_fcntls_get, .bindat, .connectat, .chflagsat, .accept4,
         .pipe2, .aio_mlock, .procctl, .ppoll, .futimens, .utimensat, .fdatasync, .fstat, .fstatat, .fhstat,
         .getdirentries, .statfs, .fstatfs, .getfsstat, .fhstatfs, .mknodat, .kevent, .cpuset_getdomain,
         .cpuset_setdomain, .getrandom, .getfhat, .fhlink, .fhlinkat, .fhreadlink, .funlinkat,
         .copy_file_range, .__sysctlbyname, .shm_open2, .shm_rename, .sigfastblock, .__realpathat,
         .close_range, .rpctls_syscall, .__specialfd, .aio_writev, .aio_readv, .fspacectl, .sched_getcpu,
         .swapoff, .kqueuex, .membarrier, .timerfd_create, .timerfd_gettime, .timerfd_settime, .kcmp,
         .getrlimitusage, .fchroot, .setcred, .exterrctl, .inotify_add_watch_at, .inotify_rm_watch,
         .getgroups, .setgroups, .jail_attach_jd, .jail_remove_jd, .kexec_load, .pdrfork, .pdwait, .renameat2,
         .pdopenpid, .pddupfd, .pdptrace, .chaltroot, .fchaltroot:
        notBuilt(call, caller, &context)
    }
}
