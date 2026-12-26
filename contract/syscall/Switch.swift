// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes

/// Step 7: the type of each call. The `switch` has no `default`, so a new entry in FreeBSD's
/// table does not compile until somebody has decided. Its last case is the list `notBuilt`:
/// whoever builds a call moves its name from there to a line of its own.
///
/// All write into the one `done`. With a result from each, the compiler gives every case its
/// own place for it, and the frame, which is under each call, grows with their number.
func perform(
    _ call: Syscall?, _ words: borrowing SyscallWords, _ caller: inout Caller, _ context: inout Sleepable,
    _ done: inout Done
) {
    // A number that is in no table of ours: unknown, obsolete, or left out by decision.
    guard let call else {
        done = noSuchCall(caller, &context)
        return
    }
    switch call {
    case .getpid: run(Getpid.self, words, &caller, &context, &done)
    case .getppid: run(Getppid.self, words, &caller, &context, &done)
    case .getuid: run(Getuid.self, words, &caller, &context, &done)
    case .geteuid: run(Geteuid.self, words, &caller, &context, &done)
    case .getgid: run(Getgid.self, words, &caller, &context, &done)
    case .getegid: run(Getegid.self, words, &caller, &context, &done)
    case .issetugid: run(Issetugid.self, words, &caller, &context, &done)
    case .thr_self: run(ThrSelf.self, words, &caller, &context, &done)
    case ._exit: run(Exit.self, words, &caller, &context, &done)
    case .thr_exit: run(ThrExit.self, words, &caller, &context, &done)
    case .sched_yield: run(SchedYield.self, words, &caller, &context, &done)
    case .cap_enter: run(CapEnter.self, words, &caller, &context, &done)
    case .cap_getmode: run(CapGetmode.self, words, &caller, &context, &done)
    case .umask: run(Umask.self, words, &caller, &context, &done)
    case .close: run(Close.self, words, &caller, &context, &done)
    case .dup: run(Dup.self, words, &caller, &context, &done)
    case .dup2: run(Dup2.self, words, &caller, &context, &done)
    case .read: run(Read.self, words, &caller, &context, &done)
    case .write: run(Write.self, words, &caller, &context, &done)
    case .readv: run(Readv.self, words, &caller, &context, &done)
    case .writev: run(Writev.self, words, &caller, &context, &done)
    case .open: run(Open.self, words, &caller, &context, &done)
    case .openat: run(Openat.self, words, &caller, &context, &done)
    case .fstatat: run(Fstatat.self, words, &caller, &context, &done)
    case .access: run(Access.self, words, &caller, &context, &done)
    case .eaccess: run(Eaccess.self, words, &caller, &context, &done)
    case .faccessat: run(Faccessat.self, words, &caller, &context, &done)
    case .readlink: run(Readlink.self, words, &caller, &context, &done)
    case .readlinkat: run(Readlinkat.self, words, &caller, &context, &done)
    case .chdir: run(Chdir.self, words, &caller, &context, &done)
    case .chroot: run(Chroot.self, words, &caller, &context, &done)
    case .__getcwd: run(Getcwd.self, words, &caller, &context, &done)
    case .mkdir: run(Mkdir.self, words, &caller, &context, &done)
    case .mkdirat: run(Mkdirat.self, words, &caller, &context, &done)
    case .mkfifo: run(Mkfifo.self, words, &caller, &context, &done)
    case .mkfifoat: run(Mkfifoat.self, words, &caller, &context, &done)
    case .mknodat: run(Mknodat.self, words, &caller, &context, &done)
    case .rmdir: run(Rmdir.self, words, &caller, &context, &done)
    case .unlink: run(Unlink.self, words, &caller, &context, &done)
    case .unlinkat: run(Unlinkat.self, words, &caller, &context, &done)
    case .funlinkat: run(Funlinkat.self, words, &caller, &context, &done)
    case .link: run(Link.self, words, &caller, &context, &done)
    case .linkat: run(Linkat.self, words, &caller, &context, &done)
    case .symlink: run(Symlink.self, words, &caller, &context, &done)
    case .symlinkat: run(Symlinkat.self, words, &caller, &context, &done)
    case .rename: run(Rename.self, words, &caller, &context, &done)
    case .renameat: run(Renameat.self, words, &caller, &context, &done)
    case .renameat2: run(Renameat2.self, words, &caller, &context, &done)
    case .revoke: run(Revoke.self, words, &caller, &context, &done)
    case .chmod: run(Chmod.self, words, &caller, &context, &done)
    case .lchmod: run(Lchmod.self, words, &caller, &context, &done)
    case .fchmod: run(Fchmod.self, words, &caller, &context, &done)
    case .fchmodat: run(Fchmodat.self, words, &caller, &context, &done)
    case .chown: run(Chown.self, words, &caller, &context, &done)
    case .lchown: run(Lchown.self, words, &caller, &context, &done)
    case .fchown: run(Fchown.self, words, &caller, &context, &done)
    case .fchownat: run(Fchownat.self, words, &caller, &context, &done)
    case .chflags: run(Chflags.self, words, &caller, &context, &done)
    case .lchflags: run(Lchflags.self, words, &caller, &context, &done)
    case .fchflags: run(Fchflags.self, words, &caller, &context, &done)
    case .chflagsat: run(Chflagsat.self, words, &caller, &context, &done)
    case .utimes: run(Utimes.self, words, &caller, &context, &done)
    case .lutimes: run(Lutimes.self, words, &caller, &context, &done)
    case .futimes: run(Futimes.self, words, &caller, &context, &done)
    case .futimesat: run(Futimesat.self, words, &caller, &context, &done)
    case .utimensat: run(Utimensat.self, words, &caller, &context, &done)
    case .futimens: run(Futimens.self, words, &caller, &context, &done)
    case .truncate: run(Truncate.self, words, &caller, &context, &done)
    case .statfs: run(Statfs.self, words, &caller, &context, &done)
    case .fstatfs: run(Fstatfs.self, words, &caller, &context, &done)
    case .getfsstat: run(Getfsstat.self, words, &caller, &context, &done)
    case .pathconf: run(Pathconf.self, words, &caller, &context, &done)
    case .lpathconf: run(Lpathconf.self, words, &caller, &context, &done)
    case .fpathconf: run(Fpathconf.self, words, &caller, &context, &done)
    case .close_range: run(CloseRange.self, words, &caller, &context, &done)
    case .getdtablesize: run(Getdtablesize.self, words, &caller, &context, &done)
    case .lseek: run(Lseek.self, words, &caller, &context, &done)
    case .pread: run(Pread.self, words, &caller, &context, &done)
    case .pwrite: run(Pwrite.self, words, &caller, &context, &done)
    case .preadv: run(Preadv.self, words, &caller, &context, &done)
    case .pwritev: run(Pwritev.self, words, &caller, &context, &done)
    case .fstat: run(Fstat.self, words, &caller, &context, &done)
    case .getdirentries: run(Getdirentries.self, words, &caller, &context, &done)
    case .fchdir: run(Fchdir.self, words, &caller, &context, &done)
    case .fchroot: run(Fchroot.self, words, &caller, &context, &done)
    case .ftruncate: run(Ftruncate.self, words, &caller, &context, &done)
    case .fsync: run(Fsync.self, words, &caller, &context, &done)
    case .fdatasync: run(Fdatasync.self, words, &caller, &context, &done)
    case .sync: run(Sync.self, words, &caller, &context, &done)
    case .flock: run(Flock.self, words, &caller, &context, &done)
    case .pipe2: run(Pipe2.self, words, &caller, &context, &done)
    case .fcntl: run(Fcntl.self, words, &caller, &context, &done)
    case .copy_file_range: run(CopyFileRange.self, words, &caller, &context, &done)
    case .ioctl: run(IoctlCall.self, words, &caller, &context, &done)
    case .cap_rights_limit: run(CapRightsLimit.self, words, &caller, &context, &done)
    case .__cap_rights_get: run(CapRightsGet.self, words, &caller, &context, &done)
    case .cap_ioctls_limit: run(CapIoctlsLimit.self, words, &caller, &context, &done)
    case .cap_ioctls_get: run(CapIoctlsGet.self, words, &caller, &context, &done)
    case .cap_fcntls_limit: run(CapFcntlsLimit.self, words, &caller, &context, &done)
    case .cap_fcntls_get: run(CapFcntlsGet.self, words, &caller, &context, &done)
    case .execve: run(Execve.self, words, &caller, &context, &done)
    case .fexecve: run(Fexecve.self, words, &caller, &context, &done)
    // MARK: notBuilt
    case .fork, .wait4, .break, .mount, .unmount, .setuid, .ptrace, .recvmsg, .sendmsg, .recvfrom, .accept,
         .getpeername, .getsockname, .kill, .profil, .ktrace, .getlogin, .setlogin, .acct, .sigaltstack,
         .reboot, .msync, .vfork, .munmap, .mprotect, .madvise, .mincore, .freebsd14_getgroups,
         .freebsd14_setgroups, .getpgrp, .setpgid, .setitimer, .swapon, .getitimer, .select, .setpriority,
         .socket, .connect, .getpriority, .bind, .setsockopt, .listen, .gettimeofday, .getrusage, .getsockopt,
         .settimeofday, .setreuid, .setregid, .sendto, .shutdown, .socketpair, .adjtime, .setsid, .quotactl,
         .nlm_syscall, .nfssvc, .lgetfh, .getfh, .sysarch, .rtprio, .semsys, .msgsys, .shmsys, .setfib,
         .ntp_adjtime, .setgid, .setegid, .seteuid, .getrlimit, .setrlimit, .__sysctl, .mlock, .munlock,
         .undelete, .getpgid, .poll, .semget, .semop, .msgget, .msgsnd, .msgrcv, .shmat, .shmdt, .shmget,
         .clock_gettime, .clock_settime, .clock_getres, .ktimer_create, .ktimer_delete, .ktimer_settime,
         .ktimer_gettime, .ktimer_getoverrun, .nanosleep, .ffclock_getcounter, .ffclock_setestimate,
         .ffclock_getestimate, .clock_nanosleep, .clock_getcpuclockid2, .ntp_gettime, .minherit, .rfork,
         .aio_read, .aio_write, .lio_listio, .fhopen, .modnext, .modstat, .modfnext, .modfind, .kldload,
         .kldunload, .kldfind, .kldnext, .kldstat, .kldfirstmod, .getsid, .setresuid, .setresgid, .aio_return,
         .aio_suspend, .aio_cancel, .aio_error, .yield, .mlockall, .munlockall, .sched_setparam,
         .sched_getparam, .sched_setscheduler, .sched_getscheduler, .sched_get_priority_max,
         .sched_get_priority_min, .sched_rr_get_interval, .utrace, .kldsym, .jail, .nnpfs_syscall, .sigprocmask,
         .sigsuspend, .sigpending, .sigtimedwait, .sigwaitinfo, .__acl_get_file, .__acl_set_file, .__acl_get_fd,
         .__acl_set_fd, .__acl_delete_file, .__acl_delete_fd, .__acl_aclcheck_file, .__acl_aclcheck_fd,
         .extattrctl, .extattr_set_file, .extattr_get_file, .extattr_delete_file, .aio_waitcomplete, .getresuid,
         .getresgid, .kqueue, .extattr_set_fd, .extattr_get_fd, .extattr_delete_fd, .__setugid, .afs3_syscall,
         .nmount, .__mac_get_proc, .__mac_set_proc, .__mac_get_fd, .__mac_get_file, .__mac_set_fd,
         .__mac_set_file, .kenv, .uuidgen, .sendfile, .mac_syscall, .ksem_close, .ksem_post, .ksem_wait,
         .ksem_trywait, .ksem_init, .ksem_open, .ksem_unlink, .ksem_getvalue, .ksem_destroy, .__mac_get_pid,
         .__mac_get_link, .__mac_set_link, .extattr_set_link, .extattr_get_link, .extattr_delete_link,
         .__mac_execve, .sigaction, .sigreturn, .getcontext, .setcontext, .swapcontext, .__acl_get_link,
         .__acl_set_link, .__acl_delete_link, .__acl_aclcheck_link, .sigwait, .thr_create, .thr_kill,
         .jail_attach, .extattr_list_fd, .extattr_list_file, .extattr_list_link, .ksem_timedwait, .thr_suspend,
         .thr_wake, .kldunloadf, .audit, .auditon, .getauid, .setauid, .getaudit, .setaudit, .getaudit_addr,
         .setaudit_addr, .auditctl, ._umtx_op, .thr_new, .sigqueue, .kmq_open, .kmq_setattr, .kmq_timedreceive,
         .kmq_timedsend, .kmq_notify, .kmq_unlink, .abort2, .thr_set_name, .aio_fsync, .rtprio_thread,
         .sctp_peeloff, .sctp_generic_sendmsg, .sctp_generic_sendmsg_iov, .sctp_generic_recvmsg, .mmap,
         .thr_kill2, .shm_unlink, .cpuset, .cpuset_setid, .cpuset_getid, .cpuset_getaffinity,
         .cpuset_setaffinity, .posix_openpt, .jail_get, .jail_set, .jail_remove, .__semctl, .msgctl, .shmctl,
         .pdfork, .pdkill, .pdgetpid, .pselect, .getloginclass, .setloginclass, .rctl_get_racct,
         .rctl_get_rules, .rctl_get_limits, .rctl_add_rule, .rctl_remove_rule, .posix_fallocate, .posix_fadvise,
         .wait6, .bindat, .connectat, .accept4, .aio_mlock, .procctl, .ppoll, .fhstat, .fhstatfs, .kevent,
         .cpuset_getdomain, .cpuset_setdomain, .getrandom, .getfhat, .fhlink, .fhlinkat, .fhreadlink,
         .__sysctlbyname, .shm_open2, .shm_rename, .sigfastblock, .__realpathat, .rpctls_syscall, .__specialfd,
         .aio_writev, .aio_readv, .fspacectl, .sched_getcpu, .swapoff, .kqueuex, .membarrier, .timerfd_create,
         .timerfd_gettime, .timerfd_settime, .kcmp, .getrlimitusage, .setcred, .exterrctl,
         .inotify_add_watch_at, .inotify_rm_watch, .getgroups, .setgroups, .jail_attach_jd, .jail_remove_jd,
         .kexec_load, .pdrfork, .pdwait, .pdopenpid, .pddupfd, .pdptrace, .chaltroot, .fchaltroot:
        done = notBuilt(call, caller, &context)
    }
}
