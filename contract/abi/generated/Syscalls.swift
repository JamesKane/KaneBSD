// SPDX-License-Identifier: BSD-2-Clause
// Written by `./kb abi` from FreeBSD's sources. Do not edit.
//
// From sys/kern/syscalls.master, back to the calls kept for FreeBSD 14.
import CFreeBSD
import KernelFoundation

public enum Syscall: UInt16 {
    case _exit = 1
    case fork = 2
    case read = 3
    case write = 4
    case open = 5
    case close = 6
    case wait4 = 7
    case link = 9
    case unlink = 10
    case chdir = 12
    case fchdir = 13
    case chmod = 15
    case chown = 16
    case `break` = 17
    case getpid = 20
    case mount = 21
    case unmount = 22
    case setuid = 23
    case getuid = 24
    case geteuid = 25
    case ptrace = 26
    case recvmsg = 27
    case sendmsg = 28
    case recvfrom = 29
    case accept = 30
    case getpeername = 31
    case getsockname = 32
    case access = 33
    case chflags = 34
    case fchflags = 35
    case sync = 36
    case kill = 37
    case getppid = 39
    case dup = 41
    case getegid = 43
    case profil = 44
    case ktrace = 45
    case getgid = 47
    case getlogin = 49
    case setlogin = 50
    case acct = 51
    case sigaltstack = 53
    case ioctl = 54
    case reboot = 55
    case revoke = 56
    case symlink = 57
    case readlink = 58
    case execve = 59
    case umask = 60
    case chroot = 61
    case msync = 65
    case vfork = 66
    case munmap = 73
    case mprotect = 74
    case madvise = 75
    case mincore = 78
    case freebsd14_getgroups = 79
    case freebsd14_setgroups = 80
    case getpgrp = 81
    case setpgid = 82
    case setitimer = 83
    case swapon = 85
    case getitimer = 86
    case getdtablesize = 89
    case dup2 = 90
    case fcntl = 92
    case select = 93
    case fsync = 95
    case setpriority = 96
    case socket = 97
    case connect = 98
    case getpriority = 100
    case bind = 104
    case setsockopt = 105
    case listen = 106
    case gettimeofday = 116
    case getrusage = 117
    case getsockopt = 118
    case readv = 120
    case writev = 121
    case settimeofday = 122
    case fchown = 123
    case fchmod = 124
    case setreuid = 126
    case setregid = 127
    case rename = 128
    case flock = 131
    case mkfifo = 132
    case sendto = 133
    case shutdown = 134
    case socketpair = 135
    case mkdir = 136
    case rmdir = 137
    case utimes = 138
    case adjtime = 140
    case setsid = 147
    case quotactl = 148
    case nlm_syscall = 154
    case nfssvc = 155
    case lgetfh = 160
    case getfh = 161
    case sysarch = 165
    case rtprio = 166
    case semsys = 169
    case msgsys = 170
    case shmsys = 171
    case setfib = 175
    case ntp_adjtime = 176
    case setgid = 181
    case setegid = 182
    case seteuid = 183
    case pathconf = 191
    case fpathconf = 192
    case getrlimit = 194
    case setrlimit = 195
    case __sysctl = 202
    case mlock = 203
    case munlock = 204
    case undelete = 205
    case futimes = 206
    case getpgid = 207
    case poll = 209
    case semget = 221
    case semop = 222
    case msgget = 225
    case msgsnd = 226
    case msgrcv = 227
    case shmat = 228
    case shmdt = 230
    case shmget = 231
    case clock_gettime = 232
    case clock_settime = 233
    case clock_getres = 234
    case ktimer_create = 235
    case ktimer_delete = 236
    case ktimer_settime = 237
    case ktimer_gettime = 238
    case ktimer_getoverrun = 239
    case nanosleep = 240
    case ffclock_getcounter = 241
    case ffclock_setestimate = 242
    case ffclock_getestimate = 243
    case clock_nanosleep = 244
    case clock_getcpuclockid2 = 247
    case ntp_gettime = 248
    case minherit = 250
    case rfork = 251
    case issetugid = 253
    case lchown = 254
    case aio_read = 255
    case aio_write = 256
    case lio_listio = 257
    case lchmod = 274
    case lutimes = 276
    case preadv = 289
    case pwritev = 290
    case fhopen = 298
    case modnext = 300
    case modstat = 301
    case modfnext = 302
    case modfind = 303
    case kldload = 304
    case kldunload = 305
    case kldfind = 306
    case kldnext = 307
    case kldstat = 308
    case kldfirstmod = 309
    case getsid = 310
    case setresuid = 311
    case setresgid = 312
    case aio_return = 314
    case aio_suspend = 315
    case aio_cancel = 316
    case aio_error = 317
    case yield = 321
    case mlockall = 324
    case munlockall = 325
    case __getcwd = 326
    case sched_setparam = 327
    case sched_getparam = 328
    case sched_setscheduler = 329
    case sched_getscheduler = 330
    case sched_yield = 331
    case sched_get_priority_max = 332
    case sched_get_priority_min = 333
    case sched_rr_get_interval = 334
    case utrace = 335
    case kldsym = 337
    case jail = 338
    case nnpfs_syscall = 339
    case sigprocmask = 340
    case sigsuspend = 341
    case sigpending = 343
    case sigtimedwait = 345
    case sigwaitinfo = 346
    case __acl_get_file = 347
    case __acl_set_file = 348
    case __acl_get_fd = 349
    case __acl_set_fd = 350
    case __acl_delete_file = 351
    case __acl_delete_fd = 352
    case __acl_aclcheck_file = 353
    case __acl_aclcheck_fd = 354
    case extattrctl = 355
    case extattr_set_file = 356
    case extattr_get_file = 357
    case extattr_delete_file = 358
    case aio_waitcomplete = 359
    case getresuid = 360
    case getresgid = 361
    case kqueue = 362
    case extattr_set_fd = 371
    case extattr_get_fd = 372
    case extattr_delete_fd = 373
    case __setugid = 374
    case eaccess = 376
    case afs3_syscall = 377
    case nmount = 378
    case __mac_get_proc = 384
    case __mac_set_proc = 385
    case __mac_get_fd = 386
    case __mac_get_file = 387
    case __mac_set_fd = 388
    case __mac_set_file = 389
    case kenv = 390
    case lchflags = 391
    case uuidgen = 392
    case sendfile = 393
    case mac_syscall = 394
    case ksem_close = 400
    case ksem_post = 401
    case ksem_wait = 402
    case ksem_trywait = 403
    case ksem_init = 404
    case ksem_open = 405
    case ksem_unlink = 406
    case ksem_getvalue = 407
    case ksem_destroy = 408
    case __mac_get_pid = 409
    case __mac_get_link = 410
    case __mac_set_link = 411
    case extattr_set_link = 412
    case extattr_get_link = 413
    case extattr_delete_link = 414
    case __mac_execve = 415
    case sigaction = 416
    case sigreturn = 417
    case getcontext = 421
    case setcontext = 422
    case swapcontext = 423
    case __acl_get_link = 425
    case __acl_set_link = 426
    case __acl_delete_link = 427
    case __acl_aclcheck_link = 428
    case sigwait = 429
    case thr_create = 430
    case thr_exit = 431
    case thr_self = 432
    case thr_kill = 433
    case jail_attach = 436
    case extattr_list_fd = 437
    case extattr_list_file = 438
    case extattr_list_link = 439
    case ksem_timedwait = 441
    case thr_suspend = 442
    case thr_wake = 443
    case kldunloadf = 444
    case audit = 445
    case auditon = 446
    case getauid = 447
    case setauid = 448
    case getaudit = 449
    case setaudit = 450
    case getaudit_addr = 451
    case setaudit_addr = 452
    case auditctl = 453
    case _umtx_op = 454
    case thr_new = 455
    case sigqueue = 456
    case kmq_open = 457
    case kmq_setattr = 458
    case kmq_timedreceive = 459
    case kmq_timedsend = 460
    case kmq_notify = 461
    case kmq_unlink = 462
    case abort2 = 463
    case thr_set_name = 464
    case aio_fsync = 465
    case rtprio_thread = 466
    case sctp_peeloff = 471
    case sctp_generic_sendmsg = 472
    case sctp_generic_sendmsg_iov = 473
    case sctp_generic_recvmsg = 474
    case pread = 475
    case pwrite = 476
    case mmap = 477
    case lseek = 478
    case truncate = 479
    case ftruncate = 480
    case thr_kill2 = 481
    case shm_unlink = 483
    case cpuset = 484
    case cpuset_setid = 485
    case cpuset_getid = 486
    case cpuset_getaffinity = 487
    case cpuset_setaffinity = 488
    case faccessat = 489
    case fchmodat = 490
    case fchownat = 491
    case fexecve = 492
    case futimesat = 494
    case linkat = 495
    case mkdirat = 496
    case mkfifoat = 497
    case openat = 499
    case readlinkat = 500
    case renameat = 501
    case symlinkat = 502
    case unlinkat = 503
    case posix_openpt = 504
    case jail_get = 506
    case jail_set = 507
    case jail_remove = 508
    case __semctl = 510
    case msgctl = 511
    case shmctl = 512
    case lpathconf = 513
    case __cap_rights_get = 515
    case cap_enter = 516
    case cap_getmode = 517
    case pdfork = 518
    case pdkill = 519
    case pdgetpid = 520
    case pselect = 522
    case getloginclass = 523
    case setloginclass = 524
    case rctl_get_racct = 525
    case rctl_get_rules = 526
    case rctl_get_limits = 527
    case rctl_add_rule = 528
    case rctl_remove_rule = 529
    case posix_fallocate = 530
    case posix_fadvise = 531
    case wait6 = 532
    case cap_rights_limit = 533
    case cap_ioctls_limit = 534
    case cap_ioctls_get = 535
    case cap_fcntls_limit = 536
    case cap_fcntls_get = 537
    case bindat = 538
    case connectat = 539
    case chflagsat = 540
    case accept4 = 541
    case pipe2 = 542
    case aio_mlock = 543
    case procctl = 544
    case ppoll = 545
    case futimens = 546
    case utimensat = 547
    case fdatasync = 550
    case fstat = 551
    case fstatat = 552
    case fhstat = 553
    case getdirentries = 554
    case statfs = 555
    case fstatfs = 556
    case getfsstat = 557
    case fhstatfs = 558
    case mknodat = 559
    case kevent = 560
    case cpuset_getdomain = 561
    case cpuset_setdomain = 562
    case getrandom = 563
    case getfhat = 564
    case fhlink = 565
    case fhlinkat = 566
    case fhreadlink = 567
    case funlinkat = 568
    case copy_file_range = 569
    case __sysctlbyname = 570
    case shm_open2 = 571
    case shm_rename = 572
    case sigfastblock = 573
    case __realpathat = 574
    case close_range = 575
    case rpctls_syscall = 576
    case __specialfd = 577
    case aio_writev = 578
    case aio_readv = 579
    case fspacectl = 580
    case sched_getcpu = 581
    case swapoff = 582
    case kqueuex = 583
    case membarrier = 584
    case timerfd_create = 585
    case timerfd_gettime = 586
    case timerfd_settime = 587
    case kcmp = 588
    case getrlimitusage = 589
    case fchroot = 590
    case setcred = 591
    case exterrctl = 592
    case inotify_add_watch_at = 593
    case inotify_rm_watch = 594
    case getgroups = 595
    case setgroups = 596
    case jail_attach_jd = 597
    case jail_remove_jd = 598
    case kexec_load = 599
    case pdrfork = 600
    case pdwait = 601
    case renameat2 = 602
    case pdopenpid = 603
    case pddupfd = 604
    case pdptrace = 605
    case chaltroot = 606
    case fchaltroot = 607

    /// Whether a program in Capsicum's capability mode may make this call.
    public var isAllowedInCapabilityMode: Bool {
        switch self {
        case ._exit, .fork, .read, .write, .close, .wait4, .break, .getpid, .setuid, .getuid, .geteuid,
             .ptrace, .recvmsg, .sendmsg, .recvfrom, .accept, .getpeername, .getsockname, .fchflags, .sync,
             .kill, .getppid, .dup, .getegid, .profil, .getgid, .getlogin, .sigaltstack, .ioctl, .umask,
             .msync, .vfork, .munmap, .mprotect, .madvise, .mincore, .freebsd14_getgroups, .getpgrp,
             .setitimer, .getitimer, .getdtablesize, .dup2, .fcntl, .select, .fsync, .setpriority, .socket,
             .getpriority, .setsockopt, .listen, .gettimeofday, .getrusage, .getsockopt, .readv, .writev,
             .fchown, .fchmod, .setreuid, .setregid, .flock, .sendto, .shutdown, .socketpair, .setsid,
             .sysarch, .rtprio, .setgid, .setegid, .seteuid, .fpathconf, .getrlimit, .setrlimit, .__sysctl,
             .mlock, .munlock, .futimes, .getpgid, .poll, .clock_gettime, .clock_getres, .ktimer_create,
             .ktimer_delete, .ktimer_settime, .ktimer_gettime, .ktimer_getoverrun, .nanosleep,
             .clock_nanosleep, .ntp_gettime, .minherit, .rfork, .issetugid, .aio_read, .aio_write,
             .lio_listio, .preadv, .pwritev, .getsid, .setresuid, .setresgid, .aio_return, .aio_suspend,
             .aio_cancel, .aio_error, .yield, .mlockall, .munlockall, .sched_setparam, .sched_getparam,
             .sched_setscheduler, .sched_getscheduler, .sched_yield, .sched_get_priority_max,
             .sched_get_priority_min, .sched_rr_get_interval, .utrace, .sigprocmask, .sigsuspend, .sigpending,
             .sigtimedwait, .sigwaitinfo, .__acl_get_fd, .__acl_set_fd, .__acl_delete_fd, .__acl_aclcheck_fd,
             .aio_waitcomplete, .getresuid, .getresgid, .kqueue, .extattr_set_fd, .extattr_get_fd,
             .extattr_delete_fd, .__mac_get_proc, .__mac_set_proc, .__mac_get_fd, .__mac_set_fd, .uuidgen,
             .sendfile, .sigaction, .sigreturn, .getcontext, .setcontext, .sigwait, .thr_create, .thr_exit,
             .thr_self, .thr_kill, .extattr_list_fd, .thr_suspend, .thr_wake, .getauid, .setauid, .getaudit,
             .setaudit, .getaudit_addr, .setaudit_addr, ._umtx_op, .thr_new, .sigqueue, .kmq_setattr,
             .kmq_timedreceive, .kmq_timedsend, .kmq_notify, .abort2, .thr_set_name, .aio_fsync,
             .rtprio_thread, .sctp_peeloff, .sctp_generic_sendmsg, .sctp_generic_sendmsg_iov,
             .sctp_generic_recvmsg, .pread, .pwrite, .mmap, .lseek, .ftruncate, .cpuset_getaffinity,
             .cpuset_setaffinity, .faccessat, .fchmodat, .fchownat, .fexecve, .futimesat, .linkat, .mkdirat,
             .mkfifoat, .openat, .readlinkat, .renameat, .symlinkat, .unlinkat, .__cap_rights_get, .cap_enter,
             .cap_getmode, .pdfork, .pdkill, .pdgetpid, .pselect, .getloginclass, .posix_fallocate,
             .posix_fadvise, .cap_rights_limit, .cap_ioctls_limit, .cap_ioctls_get, .cap_fcntls_limit,
             .cap_fcntls_get, .bindat, .connectat, .chflagsat, .accept4, .pipe2, .procctl, .ppoll, .futimens,
             .utimensat, .fdatasync, .fstat, .fstatat, .getdirentries, .fstatfs, .mknodat, .kevent,
             .cpuset_getdomain, .cpuset_setdomain, .getrandom, .funlinkat, .copy_file_range, .__sysctlbyname,
             .shm_open2, .sigfastblock, .close_range, .__specialfd, .aio_writev, .aio_readv, .fspacectl,
             .sched_getcpu, .kqueuex, .membarrier, .timerfd_create, .timerfd_gettime, .timerfd_settime,
             .getrlimitusage, .setcred, .exterrctl, .inotify_add_watch_at, .inotify_rm_watch, .getgroups,
             .pdrfork, .pdwait, .renameat2, .pdopenpid, .pdptrace:
            true
        default: false
        }
    }

    /// The last release whose programs use this call. Nil for one that is current.
    public var compatibleRelease: UInt8? {
        switch self {
        case .freebsd14_getgroups, .freebsd14_setgroups:
            14
        default: nil
        }
    }

    /// The audit event it is recorded as.
    public var auditEvent: Int32 {
        switch self {
        case .accept, .accept4:
            AUE_ACCEPT
        case .access:
            AUE_ACCESS
        case .acct:
            AUE_ACCT
        case .__acl_aclcheck_fd:
            AUE_ACL_CHECK_FD
        case .__acl_aclcheck_file:
            AUE_ACL_CHECK_FILE
        case .__acl_aclcheck_link:
            AUE_ACL_CHECK_LINK
        case .__acl_delete_fd:
            AUE_ACL_DELETE_FD
        case .__acl_delete_file:
            AUE_ACL_DELETE_FILE
        case .__acl_delete_link:
            AUE_ACL_DELETE_LINK
        case .__acl_get_fd:
            AUE_ACL_GET_FD
        case .__acl_get_file:
            AUE_ACL_GET_FILE
        case .__acl_get_link:
            AUE_ACL_GET_LINK
        case .__acl_set_fd:
            AUE_ACL_SET_FD
        case .__acl_set_file:
            AUE_ACL_SET_FILE
        case .__acl_set_link:
            AUE_ACL_SET_LINK
        case .adjtime:
            AUE_ADJTIME
        case .aio_cancel:
            AUE_AIO_CANCEL
        case .aio_error:
            AUE_AIO_ERROR
        case .aio_fsync:
            AUE_AIO_FSYNC
        case .aio_mlock:
            AUE_AIO_MLOCK
        case .aio_read:
            AUE_AIO_READ
        case .aio_readv:
            AUE_AIO_READV
        case .aio_return:
            AUE_AIO_RETURN
        case .aio_suspend:
            AUE_AIO_SUSPEND
        case .aio_waitcomplete:
            AUE_AIO_WAITCOMPLETE
        case .aio_write:
            AUE_AIO_WRITE
        case .aio_writev:
            AUE_AIO_WRITEV
        case .audit:
            AUE_AUDIT
        case .auditctl:
            AUE_AUDITCTL
        case .auditon:
            AUE_AUDITON
        case .bind:
            AUE_BIND
        case .bindat:
            AUE_BINDAT
        case .cap_enter:
            AUE_CAP_ENTER
        case .cap_fcntls_get:
            AUE_CAP_FCNTLS_GET
        case .cap_fcntls_limit:
            AUE_CAP_FCNTLS_LIMIT
        case .cap_getmode:
            AUE_CAP_GETMODE
        case .cap_ioctls_get:
            AUE_CAP_IOCTLS_GET
        case .cap_ioctls_limit:
            AUE_CAP_IOCTLS_LIMIT
        case .__cap_rights_get:
            AUE_CAP_RIGHTS_GET
        case .cap_rights_limit:
            AUE_CAP_RIGHTS_LIMIT
        case .chaltroot:
            AUE_CHALTROOT
        case .chdir:
            AUE_CHDIR
        case .chflags:
            AUE_CHFLAGS
        case .chflagsat:
            AUE_CHFLAGSAT
        case .chmod:
            AUE_CHMOD
        case .chown:
            AUE_CHOWN
        case .chroot:
            AUE_CHROOT
        case .clock_settime:
            AUE_CLOCK_SETTIME
        case .close:
            AUE_CLOSE
        case .close_range:
            AUE_CLOSERANGE
        case .connect:
            AUE_CONNECT
        case .connectat:
            AUE_CONNECTAT
        case .dup:
            AUE_DUP
        case .dup2:
            AUE_DUP2
        case .eaccess:
            AUE_EACCESS
        case .execve:
            AUE_EXECVE
        case ._exit:
            AUE_EXIT
        case .extattrctl:
            AUE_EXTATTRCTL
        case .extattr_delete_fd:
            AUE_EXTATTR_DELETE_FD
        case .extattr_delete_file:
            AUE_EXTATTR_DELETE_FILE
        case .extattr_delete_link:
            AUE_EXTATTR_DELETE_LINK
        case .extattr_get_fd:
            AUE_EXTATTR_GET_FD
        case .extattr_get_file:
            AUE_EXTATTR_GET_FILE
        case .extattr_get_link:
            AUE_EXTATTR_GET_LINK
        case .extattr_list_fd:
            AUE_EXTATTR_LIST_FD
        case .extattr_list_file:
            AUE_EXTATTR_LIST_FILE
        case .extattr_list_link:
            AUE_EXTATTR_LIST_LINK
        case .extattr_set_fd:
            AUE_EXTATTR_SET_FD
        case .extattr_set_file:
            AUE_EXTATTR_SET_FILE
        case .extattr_set_link:
            AUE_EXTATTR_SET_LINK
        case .faccessat:
            AUE_FACCESSAT
        case .fchaltroot:
            AUE_FCHALTROOT
        case .fchdir:
            AUE_FCHDIR
        case .fchflags:
            AUE_FCHFLAGS
        case .fchmod:
            AUE_FCHMOD
        case .fchmodat:
            AUE_FCHMODAT
        case .fchown:
            AUE_FCHOWN
        case .fchownat:
            AUE_FCHOWNAT
        case .fchroot:
            AUE_FCHROOT
        case .fcntl:
            AUE_FCNTL
        case .fexecve:
            AUE_FEXECVE
        case .fhopen:
            AUE_FHOPEN
        case .fhstat:
            AUE_FHSTAT
        case .fhstatfs:
            AUE_FHSTATFS
        case .flock:
            AUE_FLOCK
        case .fork:
            AUE_FORK
        case .fpathconf:
            AUE_FPATHCONF
        case .fspacectl:
            AUE_FSPACECTL
        case .fstat:
            AUE_FSTAT
        case .fstatat:
            AUE_FSTATAT
        case .fstatfs:
            AUE_FSTATFS
        case .fsync, .fdatasync:
            AUE_FSYNC
        case .ftruncate:
            AUE_FTRUNCATE
        case .futimes, .futimens:
            AUE_FUTIMES
        case .futimesat, .utimensat:
            AUE_FUTIMESAT
        case .getaudit:
            AUE_GETAUDIT
        case .getaudit_addr:
            AUE_GETAUDIT_ADDR
        case .getauid:
            AUE_GETAUID
        case .__getcwd:
            AUE_GETCWD
        case .getdirentries:
            AUE_GETDIRENTRIES
        case .getdtablesize:
            AUE_GETDTABLESIZE
        case .getegid:
            AUE_GETEGID
        case .geteuid:
            AUE_GETEUID
        case .getfsstat:
            AUE_GETFSSTAT
        case .getgid:
            AUE_GETGID
        case .freebsd14_getgroups, .getgroups:
            AUE_GETGROUPS
        case .getitimer:
            AUE_GETITIMER
        case .getlogin:
            AUE_GETLOGIN
        case .getloginclass:
            AUE_GETLOGINCLASS
        case .getpeername:
            AUE_GETPEERNAME
        case .getpgid:
            AUE_GETPGID
        case .getpgrp:
            AUE_GETPGRP
        case .getpid:
            AUE_GETPID
        case .getppid:
            AUE_GETPPID
        case .getpriority:
            AUE_GETPRIORITY
        case .getresgid:
            AUE_GETRESGID
        case .getresuid:
            AUE_GETRESUID
        case .getrlimit:
            AUE_GETRLIMIT
        case .getrusage:
            AUE_GETRUSAGE
        case .getsid:
            AUE_GETSID
        case .getsockname:
            AUE_GETSOCKNAME
        case .getsockopt:
            AUE_GETSOCKOPT
        case .gettimeofday:
            AUE_GETTIMEOFDAY
        case .getuid:
            AUE_GETUID
        case .inotify_add_watch_at, .inotify_rm_watch:
            AUE_INOTIFY
        case .ioctl:
            AUE_IOCTL
        case .issetugid:
            AUE_ISSETUGID
        case .jail:
            AUE_JAIL
        case .jail_attach, .jail_attach_jd:
            AUE_JAIL_ATTACH
        case .jail_get:
            AUE_JAIL_GET
        case .jail_remove, .jail_remove_jd:
            AUE_JAIL_REMOVE
        case .jail_set:
            AUE_JAIL_SET
        case .kevent:
            AUE_KEVENT
        case .kill:
            AUE_KILL
        case .kqueue, .kqueuex:
            AUE_KQUEUE
        case .ktrace:
            AUE_KTRACE
        case .lchflags:
            AUE_LCHFLAGS
        case .lchmod:
            AUE_LCHMOD
        case .lchown:
            AUE_LCHOWN
        case .lgetfh:
            AUE_LGETFH
        case .link:
            AUE_LINK
        case .linkat:
            AUE_LINKAT
        case .lio_listio:
            AUE_LIO_LISTIO
        case .listen:
            AUE_LISTEN
        case .lpathconf:
            AUE_LPATHCONF
        case .lseek:
            AUE_LSEEK
        case .lutimes:
            AUE_LUTIMES
        case .madvise:
            AUE_MADVISE
        case .mincore:
            AUE_MINCORE
        case .minherit:
            AUE_MINHERIT
        case .mkdir:
            AUE_MKDIR
        case .mkdirat:
            AUE_MKDIRAT
        case .mkfifo:
            AUE_MKFIFO
        case .mkfifoat:
            AUE_MKFIFOAT
        case .mknodat:
            AUE_MKNODAT
        case .mlock:
            AUE_MLOCK
        case .mlockall:
            AUE_MLOCKALL
        case .mmap:
            AUE_MMAP
        case .kldload:
            AUE_MODLOAD
        case .kldunload, .kldunloadf:
            AUE_MODUNLOAD
        case .mount:
            AUE_MOUNT
        case .mprotect:
            AUE_MPROTECT
        case .kmq_notify:
            AUE_MQ_NOTIFY
        case .kmq_open:
            AUE_MQ_OPEN
        case .kmq_setattr:
            AUE_MQ_SETATTR
        case .kmq_timedreceive:
            AUE_MQ_TIMEDRECEIVE
        case .kmq_timedsend:
            AUE_MQ_TIMEDSEND
        case .kmq_unlink:
            AUE_MQ_UNLINK
        case .msgctl:
            AUE_MSGCTL
        case .msgget:
            AUE_MSGGET
        case .msgrcv:
            AUE_MSGRCV
        case .msgsnd:
            AUE_MSGSND
        case .msgsys:
            AUE_MSGSYS
        case .msync:
            AUE_MSYNC
        case .munlock:
            AUE_MUNLOCK
        case .munlockall:
            AUE_MUNLOCKALL
        case .munmap:
            AUE_MUNMAP
        case .getfh:
            AUE_NFS_GETFH
        case .nfssvc:
            AUE_NFS_SVC
        case .nmount:
            AUE_NMOUNT
        case .ntp_adjtime:
            AUE_NTP_ADJTIME
        case .openat:
            AUE_OPENAT_RWTC
        case .open:
            AUE_OPEN_RWTC
        case .pathconf:
            AUE_PATHCONF
        case .pdfork:
            AUE_PDFORK
        case .pdgetpid:
            AUE_PDGETPID
        case .pdkill:
            AUE_PDKILL
        case .pdopenpid:
            AUE_PDOPENPID
        case .pdptrace:
            AUE_PDPTRACE
        case .pdrfork:
            AUE_PDRFORK
        case .pdwait:
            AUE_PDWAIT
        case .pipe2:
            AUE_PIPE
        case .poll, .ppoll:
            AUE_POLL
        case .posix_fadvise:
            AUE_POSIX_FADVISE
        case .posix_fallocate:
            AUE_POSIX_FALLOCATE
        case .posix_openpt:
            AUE_POSIX_OPENPT
        case .pread:
            AUE_PREAD
        case .preadv:
            AUE_PREADV
        case .procctl:
            AUE_PROCCTL
        case .profil:
            AUE_PROFILE
        case .ptrace:
            AUE_PTRACE
        case .pwrite:
            AUE_PWRITE
        case .pwritev:
            AUE_PWRITEV
        case .quotactl:
            AUE_QUOTACTL
        case .read:
            AUE_READ
        case .readlink:
            AUE_READLINK
        case .readlinkat:
            AUE_READLINKAT
        case .readv:
            AUE_READV
        case .__realpathat:
            AUE_REALPATHAT
        case .reboot:
            AUE_REBOOT
        case .recvfrom:
            AUE_RECVFROM
        case .recvmsg:
            AUE_RECVMSG
        case .rename:
            AUE_RENAME
        case .renameat, .renameat2:
            AUE_RENAMEAT
        case .revoke:
            AUE_REVOKE
        case .rfork:
            AUE_RFORK
        case .rmdir:
            AUE_RMDIR
        case .rtprio, .rtprio_thread:
            AUE_RTPRIO
        case .sctp_generic_recvmsg:
            AUE_SCTP_GENERIC_RECVMSG
        case .sctp_generic_sendmsg:
            AUE_SCTP_GENERIC_SENDMSG
        case .sctp_generic_sendmsg_iov:
            AUE_SCTP_GENERIC_SENDMSG_IOV
        case .sctp_peeloff:
            AUE_SCTP_PEELOFF
        case .select, .pselect:
            AUE_SELECT
        case .ksem_close:
            AUE_SEMCLOSE
        case .__semctl:
            AUE_SEMCTL
        case .ksem_destroy:
            AUE_SEMDESTROY
        case .semget:
            AUE_SEMGET
        case .ksem_getvalue:
            AUE_SEMGETVALUE
        case .ksem_init:
            AUE_SEMINIT
        case .semop:
            AUE_SEMOP
        case .ksem_open:
            AUE_SEMOPEN
        case .ksem_post:
            AUE_SEMPOST
        case .semsys:
            AUE_SEMSYS
        case .ksem_trywait:
            AUE_SEMTRYWAIT
        case .ksem_unlink:
            AUE_SEMUNLINK
        case .ksem_wait, .ksem_timedwait:
            AUE_SEMWAIT
        case .sendfile:
            AUE_SENDFILE
        case .sendmsg:
            AUE_SENDMSG
        case .sendto:
            AUE_SENDTO
        case .setaudit:
            AUE_SETAUDIT
        case .setaudit_addr:
            AUE_SETAUDIT_ADDR
        case .setauid:
            AUE_SETAUID
        case .setcred:
            AUE_SETCRED
        case .setegid:
            AUE_SETEGID
        case .seteuid:
            AUE_SETEUID
        case .setfib:
            AUE_SETFIB
        case .setgid:
            AUE_SETGID
        case .freebsd14_setgroups, .setgroups:
            AUE_SETGROUPS
        case .setitimer:
            AUE_SETITIMER
        case .setlogin:
            AUE_SETLOGIN
        case .setloginclass:
            AUE_SETLOGINCLASS
        case .setpgid:
            AUE_SETPGRP
        case .setpriority:
            AUE_SETPRIORITY
        case .setregid:
            AUE_SETREGID
        case .setresgid:
            AUE_SETRESGID
        case .setresuid:
            AUE_SETRESUID
        case .setreuid:
            AUE_SETREUID
        case .setrlimit:
            AUE_SETRLIMIT
        case .setsid:
            AUE_SETSID
        case .setsockopt:
            AUE_SETSOCKOPT
        case .settimeofday:
            AUE_SETTIMEOFDAY
        case .__setugid:
            AUE_SETUGID
        case .setuid:
            AUE_SETUID
        case .shmat:
            AUE_SHMAT
        case .shmctl:
            AUE_SHMCTL
        case .shmdt:
            AUE_SHMDT
        case .shmget:
            AUE_SHMGET
        case .shm_open2:
            AUE_SHMOPEN
        case .shm_rename:
            AUE_SHMRENAME
        case .shmsys:
            AUE_SHMSYS
        case .shm_unlink:
            AUE_SHMUNLINK
        case .shutdown:
            AUE_SHUTDOWN
        case .sigaction:
            AUE_SIGACTION
        case .sigaltstack:
            AUE_SIGALTSTACK
        case .sigpending:
            AUE_SIGPENDING
        case .sigprocmask:
            AUE_SIGPROCMASK
        case .sigreturn:
            AUE_SIGRETURN
        case .sigsuspend:
            AUE_SIGSUSPEND
        case .sigtimedwait, .sigwait:
            AUE_SIGWAIT
        case .socket:
            AUE_SOCKET
        case .socketpair:
            AUE_SOCKETPAIR
        case .__specialfd:
            AUE_SPECIALFD
        case .statfs:
            AUE_STATFS
        case .swapoff:
            AUE_SWAPOFF
        case .swapon:
            AUE_SWAPON
        case .symlink:
            AUE_SYMLINK
        case .symlinkat:
            AUE_SYMLINKAT
        case .sync:
            AUE_SYNC
        case .sysarch:
            AUE_SYSARCH
        case .__sysctl, .__sysctlbyname:
            AUE_SYSCTL
        case .thr_create:
            AUE_THR_CREATE
        case .thr_exit:
            AUE_THR_EXIT
        case .thr_kill:
            AUE_THR_KILL
        case .thr_kill2:
            AUE_THR_KILL2
        case .thr_new:
            AUE_THR_NEW
        case .timerfd_create, .timerfd_gettime, .timerfd_settime:
            AUE_TIMERFD
        case .truncate:
            AUE_TRUNCATE
        case .umask:
            AUE_UMASK
        case .unmount:
            AUE_UMOUNT
        case .undelete:
            AUE_UNDELETE
        case .unlink:
            AUE_UNLINK
        case .unlinkat, .funlinkat:
            AUE_UNLINKAT
        case .utimes:
            AUE_UTIMES
        case .vfork:
            AUE_VFORK
        case .wait4:
            AUE_WAIT4
        case .wait6:
            AUE_WAIT6
        case .write:
            AUE_WRITE
        case .writev:
            AUE_WRITEV
        default: AUE_NULL
        }
    }

    /// Its name, for the log.
    public var name: StaticString {
        switch self {
        case ._exit:
            "_exit"
        case .fork:
            "fork"
        case .read:
            "read"
        case .write:
            "write"
        case .open:
            "open"
        case .close:
            "close"
        case .wait4:
            "wait4"
        case .link:
            "link"
        case .unlink:
            "unlink"
        case .chdir:
            "chdir"
        case .fchdir:
            "fchdir"
        case .chmod:
            "chmod"
        case .chown:
            "chown"
        case .break:
            "break"
        case .getpid:
            "getpid"
        case .mount:
            "mount"
        case .unmount:
            "unmount"
        case .setuid:
            "setuid"
        case .getuid:
            "getuid"
        case .geteuid:
            "geteuid"
        case .ptrace:
            "ptrace"
        case .recvmsg:
            "recvmsg"
        case .sendmsg:
            "sendmsg"
        case .recvfrom:
            "recvfrom"
        case .accept:
            "accept"
        case .getpeername:
            "getpeername"
        case .getsockname:
            "getsockname"
        case .access:
            "access"
        case .chflags:
            "chflags"
        case .fchflags:
            "fchflags"
        case .sync:
            "sync"
        case .kill:
            "kill"
        case .getppid:
            "getppid"
        case .dup:
            "dup"
        case .getegid:
            "getegid"
        case .profil:
            "profil"
        case .ktrace:
            "ktrace"
        case .getgid:
            "getgid"
        case .getlogin:
            "getlogin"
        case .setlogin:
            "setlogin"
        case .acct:
            "acct"
        case .sigaltstack:
            "sigaltstack"
        case .ioctl:
            "ioctl"
        case .reboot:
            "reboot"
        case .revoke:
            "revoke"
        case .symlink:
            "symlink"
        case .readlink:
            "readlink"
        case .execve:
            "execve"
        case .umask:
            "umask"
        case .chroot:
            "chroot"
        case .msync:
            "msync"
        case .vfork:
            "vfork"
        case .munmap:
            "munmap"
        case .mprotect:
            "mprotect"
        case .madvise:
            "madvise"
        case .mincore:
            "mincore"
        case .freebsd14_getgroups:
            "freebsd14_getgroups"
        case .freebsd14_setgroups:
            "freebsd14_setgroups"
        case .getpgrp:
            "getpgrp"
        case .setpgid:
            "setpgid"
        case .setitimer:
            "setitimer"
        case .swapon:
            "swapon"
        case .getitimer:
            "getitimer"
        case .getdtablesize:
            "getdtablesize"
        case .dup2:
            "dup2"
        case .fcntl:
            "fcntl"
        case .select:
            "select"
        case .fsync:
            "fsync"
        case .setpriority:
            "setpriority"
        case .socket:
            "socket"
        case .connect:
            "connect"
        case .getpriority:
            "getpriority"
        case .bind:
            "bind"
        case .setsockopt:
            "setsockopt"
        case .listen:
            "listen"
        case .gettimeofday:
            "gettimeofday"
        case .getrusage:
            "getrusage"
        case .getsockopt:
            "getsockopt"
        case .readv:
            "readv"
        case .writev:
            "writev"
        case .settimeofday:
            "settimeofday"
        case .fchown:
            "fchown"
        case .fchmod:
            "fchmod"
        case .setreuid:
            "setreuid"
        case .setregid:
            "setregid"
        case .rename:
            "rename"
        case .flock:
            "flock"
        case .mkfifo:
            "mkfifo"
        case .sendto:
            "sendto"
        case .shutdown:
            "shutdown"
        case .socketpair:
            "socketpair"
        case .mkdir:
            "mkdir"
        case .rmdir:
            "rmdir"
        case .utimes:
            "utimes"
        case .adjtime:
            "adjtime"
        case .setsid:
            "setsid"
        case .quotactl:
            "quotactl"
        case .nlm_syscall:
            "nlm_syscall"
        case .nfssvc:
            "nfssvc"
        case .lgetfh:
            "lgetfh"
        case .getfh:
            "getfh"
        case .sysarch:
            "sysarch"
        case .rtprio:
            "rtprio"
        case .semsys:
            "semsys"
        case .msgsys:
            "msgsys"
        case .shmsys:
            "shmsys"
        case .setfib:
            "setfib"
        case .ntp_adjtime:
            "ntp_adjtime"
        case .setgid:
            "setgid"
        case .setegid:
            "setegid"
        case .seteuid:
            "seteuid"
        case .pathconf:
            "pathconf"
        case .fpathconf:
            "fpathconf"
        case .getrlimit:
            "getrlimit"
        case .setrlimit:
            "setrlimit"
        case .__sysctl:
            "__sysctl"
        case .mlock:
            "mlock"
        case .munlock:
            "munlock"
        case .undelete:
            "undelete"
        case .futimes:
            "futimes"
        case .getpgid:
            "getpgid"
        case .poll:
            "poll"
        case .semget:
            "semget"
        case .semop:
            "semop"
        case .msgget:
            "msgget"
        case .msgsnd:
            "msgsnd"
        case .msgrcv:
            "msgrcv"
        case .shmat:
            "shmat"
        case .shmdt:
            "shmdt"
        case .shmget:
            "shmget"
        case .clock_gettime:
            "clock_gettime"
        case .clock_settime:
            "clock_settime"
        case .clock_getres:
            "clock_getres"
        case .ktimer_create:
            "ktimer_create"
        case .ktimer_delete:
            "ktimer_delete"
        case .ktimer_settime:
            "ktimer_settime"
        case .ktimer_gettime:
            "ktimer_gettime"
        case .ktimer_getoverrun:
            "ktimer_getoverrun"
        case .nanosleep:
            "nanosleep"
        case .ffclock_getcounter:
            "ffclock_getcounter"
        case .ffclock_setestimate:
            "ffclock_setestimate"
        case .ffclock_getestimate:
            "ffclock_getestimate"
        case .clock_nanosleep:
            "clock_nanosleep"
        case .clock_getcpuclockid2:
            "clock_getcpuclockid2"
        case .ntp_gettime:
            "ntp_gettime"
        case .minherit:
            "minherit"
        case .rfork:
            "rfork"
        case .issetugid:
            "issetugid"
        case .lchown:
            "lchown"
        case .aio_read:
            "aio_read"
        case .aio_write:
            "aio_write"
        case .lio_listio:
            "lio_listio"
        case .lchmod:
            "lchmod"
        case .lutimes:
            "lutimes"
        case .preadv:
            "preadv"
        case .pwritev:
            "pwritev"
        case .fhopen:
            "fhopen"
        case .modnext:
            "modnext"
        case .modstat:
            "modstat"
        case .modfnext:
            "modfnext"
        case .modfind:
            "modfind"
        case .kldload:
            "kldload"
        case .kldunload:
            "kldunload"
        case .kldfind:
            "kldfind"
        case .kldnext:
            "kldnext"
        case .kldstat:
            "kldstat"
        case .kldfirstmod:
            "kldfirstmod"
        case .getsid:
            "getsid"
        case .setresuid:
            "setresuid"
        case .setresgid:
            "setresgid"
        case .aio_return:
            "aio_return"
        case .aio_suspend:
            "aio_suspend"
        case .aio_cancel:
            "aio_cancel"
        case .aio_error:
            "aio_error"
        case .yield:
            "yield"
        case .mlockall:
            "mlockall"
        case .munlockall:
            "munlockall"
        case .__getcwd:
            "__getcwd"
        case .sched_setparam:
            "sched_setparam"
        case .sched_getparam:
            "sched_getparam"
        case .sched_setscheduler:
            "sched_setscheduler"
        case .sched_getscheduler:
            "sched_getscheduler"
        case .sched_yield:
            "sched_yield"
        case .sched_get_priority_max:
            "sched_get_priority_max"
        case .sched_get_priority_min:
            "sched_get_priority_min"
        case .sched_rr_get_interval:
            "sched_rr_get_interval"
        case .utrace:
            "utrace"
        case .kldsym:
            "kldsym"
        case .jail:
            "jail"
        case .nnpfs_syscall:
            "nnpfs_syscall"
        case .sigprocmask:
            "sigprocmask"
        case .sigsuspend:
            "sigsuspend"
        case .sigpending:
            "sigpending"
        case .sigtimedwait:
            "sigtimedwait"
        case .sigwaitinfo:
            "sigwaitinfo"
        case .__acl_get_file:
            "__acl_get_file"
        case .__acl_set_file:
            "__acl_set_file"
        case .__acl_get_fd:
            "__acl_get_fd"
        case .__acl_set_fd:
            "__acl_set_fd"
        case .__acl_delete_file:
            "__acl_delete_file"
        case .__acl_delete_fd:
            "__acl_delete_fd"
        case .__acl_aclcheck_file:
            "__acl_aclcheck_file"
        case .__acl_aclcheck_fd:
            "__acl_aclcheck_fd"
        case .extattrctl:
            "extattrctl"
        case .extattr_set_file:
            "extattr_set_file"
        case .extattr_get_file:
            "extattr_get_file"
        case .extattr_delete_file:
            "extattr_delete_file"
        case .aio_waitcomplete:
            "aio_waitcomplete"
        case .getresuid:
            "getresuid"
        case .getresgid:
            "getresgid"
        case .kqueue:
            "kqueue"
        case .extattr_set_fd:
            "extattr_set_fd"
        case .extattr_get_fd:
            "extattr_get_fd"
        case .extattr_delete_fd:
            "extattr_delete_fd"
        case .__setugid:
            "__setugid"
        case .eaccess:
            "eaccess"
        case .afs3_syscall:
            "afs3_syscall"
        case .nmount:
            "nmount"
        case .__mac_get_proc:
            "__mac_get_proc"
        case .__mac_set_proc:
            "__mac_set_proc"
        case .__mac_get_fd:
            "__mac_get_fd"
        case .__mac_get_file:
            "__mac_get_file"
        case .__mac_set_fd:
            "__mac_set_fd"
        case .__mac_set_file:
            "__mac_set_file"
        case .kenv:
            "kenv"
        case .lchflags:
            "lchflags"
        case .uuidgen:
            "uuidgen"
        case .sendfile:
            "sendfile"
        case .mac_syscall:
            "mac_syscall"
        case .ksem_close:
            "ksem_close"
        case .ksem_post:
            "ksem_post"
        case .ksem_wait:
            "ksem_wait"
        case .ksem_trywait:
            "ksem_trywait"
        case .ksem_init:
            "ksem_init"
        case .ksem_open:
            "ksem_open"
        case .ksem_unlink:
            "ksem_unlink"
        case .ksem_getvalue:
            "ksem_getvalue"
        case .ksem_destroy:
            "ksem_destroy"
        case .__mac_get_pid:
            "__mac_get_pid"
        case .__mac_get_link:
            "__mac_get_link"
        case .__mac_set_link:
            "__mac_set_link"
        case .extattr_set_link:
            "extattr_set_link"
        case .extattr_get_link:
            "extattr_get_link"
        case .extattr_delete_link:
            "extattr_delete_link"
        case .__mac_execve:
            "__mac_execve"
        case .sigaction:
            "sigaction"
        case .sigreturn:
            "sigreturn"
        case .getcontext:
            "getcontext"
        case .setcontext:
            "setcontext"
        case .swapcontext:
            "swapcontext"
        case .__acl_get_link:
            "__acl_get_link"
        case .__acl_set_link:
            "__acl_set_link"
        case .__acl_delete_link:
            "__acl_delete_link"
        case .__acl_aclcheck_link:
            "__acl_aclcheck_link"
        case .sigwait:
            "sigwait"
        case .thr_create:
            "thr_create"
        case .thr_exit:
            "thr_exit"
        case .thr_self:
            "thr_self"
        case .thr_kill:
            "thr_kill"
        case .jail_attach:
            "jail_attach"
        case .extattr_list_fd:
            "extattr_list_fd"
        case .extattr_list_file:
            "extattr_list_file"
        case .extattr_list_link:
            "extattr_list_link"
        case .ksem_timedwait:
            "ksem_timedwait"
        case .thr_suspend:
            "thr_suspend"
        case .thr_wake:
            "thr_wake"
        case .kldunloadf:
            "kldunloadf"
        case .audit:
            "audit"
        case .auditon:
            "auditon"
        case .getauid:
            "getauid"
        case .setauid:
            "setauid"
        case .getaudit:
            "getaudit"
        case .setaudit:
            "setaudit"
        case .getaudit_addr:
            "getaudit_addr"
        case .setaudit_addr:
            "setaudit_addr"
        case .auditctl:
            "auditctl"
        case ._umtx_op:
            "_umtx_op"
        case .thr_new:
            "thr_new"
        case .sigqueue:
            "sigqueue"
        case .kmq_open:
            "kmq_open"
        case .kmq_setattr:
            "kmq_setattr"
        case .kmq_timedreceive:
            "kmq_timedreceive"
        case .kmq_timedsend:
            "kmq_timedsend"
        case .kmq_notify:
            "kmq_notify"
        case .kmq_unlink:
            "kmq_unlink"
        case .abort2:
            "abort2"
        case .thr_set_name:
            "thr_set_name"
        case .aio_fsync:
            "aio_fsync"
        case .rtprio_thread:
            "rtprio_thread"
        case .sctp_peeloff:
            "sctp_peeloff"
        case .sctp_generic_sendmsg:
            "sctp_generic_sendmsg"
        case .sctp_generic_sendmsg_iov:
            "sctp_generic_sendmsg_iov"
        case .sctp_generic_recvmsg:
            "sctp_generic_recvmsg"
        case .pread:
            "pread"
        case .pwrite:
            "pwrite"
        case .mmap:
            "mmap"
        case .lseek:
            "lseek"
        case .truncate:
            "truncate"
        case .ftruncate:
            "ftruncate"
        case .thr_kill2:
            "thr_kill2"
        case .shm_unlink:
            "shm_unlink"
        case .cpuset:
            "cpuset"
        case .cpuset_setid:
            "cpuset_setid"
        case .cpuset_getid:
            "cpuset_getid"
        case .cpuset_getaffinity:
            "cpuset_getaffinity"
        case .cpuset_setaffinity:
            "cpuset_setaffinity"
        case .faccessat:
            "faccessat"
        case .fchmodat:
            "fchmodat"
        case .fchownat:
            "fchownat"
        case .fexecve:
            "fexecve"
        case .futimesat:
            "futimesat"
        case .linkat:
            "linkat"
        case .mkdirat:
            "mkdirat"
        case .mkfifoat:
            "mkfifoat"
        case .openat:
            "openat"
        case .readlinkat:
            "readlinkat"
        case .renameat:
            "renameat"
        case .symlinkat:
            "symlinkat"
        case .unlinkat:
            "unlinkat"
        case .posix_openpt:
            "posix_openpt"
        case .jail_get:
            "jail_get"
        case .jail_set:
            "jail_set"
        case .jail_remove:
            "jail_remove"
        case .__semctl:
            "__semctl"
        case .msgctl:
            "msgctl"
        case .shmctl:
            "shmctl"
        case .lpathconf:
            "lpathconf"
        case .__cap_rights_get:
            "__cap_rights_get"
        case .cap_enter:
            "cap_enter"
        case .cap_getmode:
            "cap_getmode"
        case .pdfork:
            "pdfork"
        case .pdkill:
            "pdkill"
        case .pdgetpid:
            "pdgetpid"
        case .pselect:
            "pselect"
        case .getloginclass:
            "getloginclass"
        case .setloginclass:
            "setloginclass"
        case .rctl_get_racct:
            "rctl_get_racct"
        case .rctl_get_rules:
            "rctl_get_rules"
        case .rctl_get_limits:
            "rctl_get_limits"
        case .rctl_add_rule:
            "rctl_add_rule"
        case .rctl_remove_rule:
            "rctl_remove_rule"
        case .posix_fallocate:
            "posix_fallocate"
        case .posix_fadvise:
            "posix_fadvise"
        case .wait6:
            "wait6"
        case .cap_rights_limit:
            "cap_rights_limit"
        case .cap_ioctls_limit:
            "cap_ioctls_limit"
        case .cap_ioctls_get:
            "cap_ioctls_get"
        case .cap_fcntls_limit:
            "cap_fcntls_limit"
        case .cap_fcntls_get:
            "cap_fcntls_get"
        case .bindat:
            "bindat"
        case .connectat:
            "connectat"
        case .chflagsat:
            "chflagsat"
        case .accept4:
            "accept4"
        case .pipe2:
            "pipe2"
        case .aio_mlock:
            "aio_mlock"
        case .procctl:
            "procctl"
        case .ppoll:
            "ppoll"
        case .futimens:
            "futimens"
        case .utimensat:
            "utimensat"
        case .fdatasync:
            "fdatasync"
        case .fstat:
            "fstat"
        case .fstatat:
            "fstatat"
        case .fhstat:
            "fhstat"
        case .getdirentries:
            "getdirentries"
        case .statfs:
            "statfs"
        case .fstatfs:
            "fstatfs"
        case .getfsstat:
            "getfsstat"
        case .fhstatfs:
            "fhstatfs"
        case .mknodat:
            "mknodat"
        case .kevent:
            "kevent"
        case .cpuset_getdomain:
            "cpuset_getdomain"
        case .cpuset_setdomain:
            "cpuset_setdomain"
        case .getrandom:
            "getrandom"
        case .getfhat:
            "getfhat"
        case .fhlink:
            "fhlink"
        case .fhlinkat:
            "fhlinkat"
        case .fhreadlink:
            "fhreadlink"
        case .funlinkat:
            "funlinkat"
        case .copy_file_range:
            "copy_file_range"
        case .__sysctlbyname:
            "__sysctlbyname"
        case .shm_open2:
            "shm_open2"
        case .shm_rename:
            "shm_rename"
        case .sigfastblock:
            "sigfastblock"
        case .__realpathat:
            "__realpathat"
        case .close_range:
            "close_range"
        case .rpctls_syscall:
            "rpctls_syscall"
        case .__specialfd:
            "__specialfd"
        case .aio_writev:
            "aio_writev"
        case .aio_readv:
            "aio_readv"
        case .fspacectl:
            "fspacectl"
        case .sched_getcpu:
            "sched_getcpu"
        case .swapoff:
            "swapoff"
        case .kqueuex:
            "kqueuex"
        case .membarrier:
            "membarrier"
        case .timerfd_create:
            "timerfd_create"
        case .timerfd_gettime:
            "timerfd_gettime"
        case .timerfd_settime:
            "timerfd_settime"
        case .kcmp:
            "kcmp"
        case .getrlimitusage:
            "getrlimitusage"
        case .fchroot:
            "fchroot"
        case .setcred:
            "setcred"
        case .exterrctl:
            "exterrctl"
        case .inotify_add_watch_at:
            "inotify_add_watch_at"
        case .inotify_rm_watch:
            "inotify_rm_watch"
        case .getgroups:
            "getgroups"
        case .setgroups:
            "setgroups"
        case .jail_attach_jd:
            "jail_attach_jd"
        case .jail_remove_jd:
            "jail_remove_jd"
        case .kexec_load:
            "kexec_load"
        case .pdrfork:
            "pdrfork"
        case .pdwait:
            "pdwait"
        case .renameat2:
            "renameat2"
        case .pdopenpid:
            "pdopenpid"
        case .pddupfd:
            "pddupfd"
        case .pdptrace:
            "pdptrace"
        case .chaltroot:
            "chaltroot"
        case .fchaltroot:
            "fchaltroot"
        }
    }

    /// How many arguments it takes, one word each.
    public var argumentCount: Int {
        switch self {
        case ._exit, .close, .unlink, .chdir, .fchdir, .break, .setuid, .dup, .setlogin, .acct, .reboot,
             .revoke, .umask, .chroot, .swapon, .fsync, .rmdir, .setfib, .ntp_adjtime, .setgid, .setegid,
             .seteuid, .undelete, .getpgid, .shmdt, .ktimer_delete, .ktimer_getoverrun, .ffclock_getcounter,
             .ffclock_setestimate, .ffclock_getestimate, .ntp_gettime, .rfork, .aio_read, .aio_write,
             .modnext, .modfnext, .modfind, .kldload, .kldunload, .kldfind, .kldnext, .kldfirstmod, .getsid,
             .aio_return, .aio_error, .mlockall, .sched_getscheduler, .sched_get_priority_max,
             .sched_get_priority_min, .jail, .sigsuspend, .sigpending, .__setugid, .__mac_get_proc,
             .__mac_set_proc, .ksem_close, .ksem_post, .ksem_wait, .ksem_trywait, .ksem_unlink, .ksem_destroy,
             .sigreturn, .getcontext, .setcontext, .thr_exit, .thr_self, .jail_attach, .thr_suspend,
             .thr_wake, .getauid, .setauid, .getaudit, .setaudit, .auditctl, .kmq_unlink, .shm_unlink,
             .cpuset, .posix_openpt, .jail_remove, .cap_getmode, .setloginclass, .aio_mlock, .fdatasync,
             .rpctls_syscall, .aio_writev, .aio_readv, .kqueuex, .fchroot, .jail_attach_jd, .jail_remove_jd,
             .chaltroot, .fchaltroot:
            1
        case .link, .chmod, .unmount, .access, .chflags, .fchflags, .kill, .getlogin, .sigaltstack, .symlink,
             .munmap, .freebsd14_getgroups, .freebsd14_setgroups, .setpgid, .getitimer, .dup2, .getpriority,
             .listen, .gettimeofday, .getrusage, .settimeofday, .fchmod, .setreuid, .setregid, .rename,
             .flock, .mkfifo, .shutdown, .mkdir, .utimes, .adjtime, .nfssvc, .lgetfh, .getfh, .sysarch,
             .pathconf, .fpathconf, .getrlimit, .setrlimit, .mlock, .munlock, .futimes, .msgget,
             .clock_gettime, .clock_settime, .clock_getres, .ktimer_gettime, .nanosleep, .lchmod, .lutimes,
             .fhopen, .modstat, .kldstat, .aio_cancel, .__getcwd, .sched_setparam, .sched_getparam,
             .sched_rr_get_interval, .utrace, .sigwaitinfo, .__acl_delete_file, .__acl_delete_fd,
             .aio_waitcomplete, .eaccess, .__mac_get_fd, .__mac_get_file, .__mac_set_fd, .__mac_set_file,
             .lchflags, .uuidgen, .ksem_init, .ksem_getvalue, .__mac_get_pid, .__mac_get_link,
             .__mac_set_link, .swapcontext, .__acl_delete_link, .sigwait, .thr_kill, .ksem_timedwait,
             .kldunloadf, .audit, .getaudit_addr, .setaudit_addr, .thr_new, .kmq_notify, .thr_set_name,
             .aio_fsync, .sctp_peeloff, .truncate, .ftruncate, .lpathconf, .pdfork, .pdkill, .pdgetpid,
             .getloginclass, .cap_rights_limit, .cap_fcntls_limit, .cap_fcntls_get, .pipe2, .futimens, .fstat,
             .fhstat, .statfs, .fstatfs, .fhstatfs, .fhlink, .sigfastblock, .swapoff, .timerfd_create,
             .timerfd_gettime, .inotify_rm_watch, .getgroups, .setgroups, .pdopenpid:
            2
        case .read, .write, .open, .chown, .recvmsg, .sendmsg, .accept, .getpeername, .getsockname, .ioctl,
             .readlink, .execve, .msync, .mprotect, .madvise, .mincore, .setitimer, .fcntl, .setpriority,
             .socket, .connect, .bind, .readv, .writev, .fchown, .rtprio, .poll, .semget, .semop, .shmat,
             .shmget, .ktimer_create, .clock_getcpuclockid2, .minherit, .lchown, .setresuid, .setresgid,
             .aio_suspend, .sched_setscheduler, .kldsym, .sigprocmask, .sigtimedwait, .__acl_get_file,
             .__acl_set_file, .__acl_get_fd, .__acl_set_fd, .__acl_aclcheck_file, .__acl_aclcheck_fd,
             .extattr_delete_file, .getresuid, .getresgid, .extattr_delete_fd, .nmount, .mac_syscall,
             .extattr_delete_link, .sigaction, .__acl_get_link, .__acl_set_link, .__acl_aclcheck_link,
             .thr_create, .auditon, .sigqueue, .kmq_setattr, .abort2, .rtprio_thread, .lseek, .thr_kill2,
             .cpuset_setid, .fexecve, .futimesat, .mkdirat, .mkfifoat, .symlinkat, .unlinkat, .jail_get,
             .jail_set, .msgctl, .shmctl, .__cap_rights_get, .posix_fallocate, .cap_ioctls_limit,
             .cap_ioctls_get, .getfsstat, .getrandom, .fhlinkat, .fhreadlink, .shm_rename, .close_range,
             .__specialfd, .membarrier, .getrlimitusage, .setcred, .exterrctl, .pdrfork, .pddupfd:
            3
        case .wait4, .mount, .ptrace, .profil, .ktrace, .socketpair, .quotactl, .nlm_syscall, .shmsys,
             .msgsnd, .ktimer_settime, .clock_nanosleep, .lio_listio, .preadv, .pwritev, .kenv, .__mac_execve,
             .extattr_list_fd, .extattr_list_file, .extattr_list_link, .kmq_open, .pread, .pwrite,
             .cpuset_getid, .faccessat, .fchmodat, .openat, .readlinkat, .renameat, .__semctl,
             .rctl_get_racct, .rctl_get_rules, .rctl_get_limits, .rctl_add_rule, .rctl_remove_rule,
             .posix_fadvise, .bindat, .connectat, .chflagsat, .accept4, .procctl, .ppoll, .utimensat,
             .fstatat, .getdirentries, .mknodat, .getfhat, .funlinkat, .timerfd_settime,
             .inotify_add_watch_at, .kexec_load:
            4
        case .select, .setsockopt, .getsockopt, .semsys, .msgrcv, .nnpfs_syscall, .extattrctl,
             .extattr_set_file, .extattr_get_file, .extattr_set_fd, .extattr_get_fd, .ksem_open,
             .extattr_set_link, .extattr_get_link, ._umtx_op, .kmq_timedreceive, .kmq_timedsend,
             .cpuset_getaffinity, .cpuset_setaffinity, .fchownat, .linkat, .shm_open2, .__realpathat,
             .fspacectl, .kcmp, .pdwait, .renameat2, .pdptrace:
            5
        case .recvfrom, .sendto, .msgsys, .__sysctl, .mmap, .pselect, .wait6, .kevent, .cpuset_getdomain,
             .cpuset_setdomain, .copy_file_range, .__sysctlbyname:
            6
        case .afs3_syscall, .sendfile, .sctp_generic_sendmsg, .sctp_generic_sendmsg_iov,
             .sctp_generic_recvmsg:
            7
        default: 0
        }
    }

    /// One past the last number in FreeBSD's table: stock's `SYS_MAXSYSCALL`.
    public static var tableSize: UInt32 { 608 }
}

public struct _exit_arguments {
    public let rval: Int32
    public init(_ words: borrowing SyscallWords) {
        self.rval = Int32(truncatingIfNeeded: words[0])
    }
}

public struct read_arguments {
    public let fd: Int32
    public let buf: UserOutput  // void *
    public let nbyte: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
        self.nbyte = UInt(truncatingIfNeeded: words[2])
    }
}

public struct write_arguments {
    public let fd: Int32
    public let buf: UserInput  // const void *
    public let nbyte: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.buf = UserInput(truncatingIfNeeded: words[1])
        self.nbyte = UInt(truncatingIfNeeded: words[2])
    }
}

public struct open_arguments {
    public let path: UserInput  // const char *
    public let flags: Int32
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
    }
}

public struct close_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct wait4_arguments {
    public let pid: Int32
    public let status: UserOutput  // int *
    public let options: Int32
    public let rusage: UserOutput  // struct rusage *
    public init(_ words: borrowing SyscallWords) {
        self.pid = Int32(truncatingIfNeeded: words[0])
        self.status = UserOutput(truncatingIfNeeded: words[1])
        self.options = Int32(truncatingIfNeeded: words[2])
        self.rusage = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct link_arguments {
    public let path: UserInput  // const char *
    public let link: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.link = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct unlink_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct chdir_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct fchdir_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct chmod_arguments {
    public let path: UserInput  // const char *
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.mode = mode_t(truncatingIfNeeded: words[1])
    }
}

public struct chown_arguments {
    public let path: UserInput  // const char *
    public let uid: Int32
    public let gid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.uid = Int32(truncatingIfNeeded: words[1])
        self.gid = Int32(truncatingIfNeeded: words[2])
    }
}

public struct break_arguments {
    public let nsize: UserInput  // char *
    public init(_ words: borrowing SyscallWords) {
        self.nsize = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct mount_arguments {
    public let type: UserInput  // const char *
    public let path: UserInput  // const char *
    public let flags: Int32
    public let data: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.type = UserInput(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
        self.data = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct unmount_arguments {
    public let path: UserInput  // const char *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct setuid_arguments {
    public let uid: uid_t
    public init(_ words: borrowing SyscallWords) {
        self.uid = uid_t(truncatingIfNeeded: words[0])
    }
}

public struct ptrace_arguments {
    public let req: Int32
    public let pid: pid_t
    public let addr: UserInOut  // caddr_t
    public let data: Int32
    public init(_ words: borrowing SyscallWords) {
        self.req = Int32(truncatingIfNeeded: words[0])
        self.pid = pid_t(truncatingIfNeeded: words[1])
        self.addr = UserInOut(truncatingIfNeeded: words[2])
        self.data = Int32(truncatingIfNeeded: words[3])
    }
}

public struct recvmsg_arguments {
    public let s: Int32
    public let msg: UserInOut  // struct msghdr *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.msg = UserInOut(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct sendmsg_arguments {
    public let s: Int32
    public let msg: UserInput  // const struct msghdr *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.msg = UserInput(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct recvfrom_arguments {
    public let s: Int32
    public let buf: UserOutput  // void *
    public let len: UInt
    public let flags: Int32
    public let from: UserOutput  // struct sockaddr *
    public let fromlenaddr: UserInOut  // __socklen_t *
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
        self.len = UInt(truncatingIfNeeded: words[2])
        self.flags = Int32(truncatingIfNeeded: words[3])
        self.from = UserOutput(truncatingIfNeeded: words[4])
        self.fromlenaddr = UserInOut(truncatingIfNeeded: words[5])
    }
}

public struct accept_arguments {
    public let s: Int32
    public let name: UserOutput  // struct sockaddr *
    public let anamelen: UserInOut  // __socklen_t *
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.name = UserOutput(truncatingIfNeeded: words[1])
        self.anamelen = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct getpeername_arguments {
    public let fdes: Int32
    public let asa: UserOutput  // struct sockaddr *
    public let alen: UserInOut  // __socklen_t *
    public init(_ words: borrowing SyscallWords) {
        self.fdes = Int32(truncatingIfNeeded: words[0])
        self.asa = UserOutput(truncatingIfNeeded: words[1])
        self.alen = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct getsockname_arguments {
    public let fdes: Int32
    public let asa: UserOutput  // struct sockaddr *
    public let alen: UserInOut  // __socklen_t *
    public init(_ words: borrowing SyscallWords) {
        self.fdes = Int32(truncatingIfNeeded: words[0])
        self.asa = UserOutput(truncatingIfNeeded: words[1])
        self.alen = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct access_arguments {
    public let path: UserInput  // const char *
    public let amode: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.amode = Int32(truncatingIfNeeded: words[1])
    }
}

public struct chflags_arguments {
    public let path: UserInput  // const char *
    public let flags: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.flags = UInt(truncatingIfNeeded: words[1])
    }
}

public struct fchflags_arguments {
    public let fd: Int32
    public let flags: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.flags = UInt(truncatingIfNeeded: words[1])
    }
}

public struct kill_arguments {
    public let pid: Int32
    public let signum: Int32
    public init(_ words: borrowing SyscallWords) {
        self.pid = Int32(truncatingIfNeeded: words[0])
        self.signum = Int32(truncatingIfNeeded: words[1])
    }
}

public struct dup_arguments {
    public let fd: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.fd = UInt32(truncatingIfNeeded: words[0])
    }
}

public struct profil_arguments {
    public let samples: UserOutput  // char *
    public let size: UInt
    public let offset: UInt
    public let scale: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.samples = UserOutput(truncatingIfNeeded: words[0])
        self.size = UInt(truncatingIfNeeded: words[1])
        self.offset = UInt(truncatingIfNeeded: words[2])
        self.scale = UInt32(truncatingIfNeeded: words[3])
    }
}

public struct ktrace_arguments {
    public let fname: UserInput  // const char *
    public let ops: Int32
    public let facs: Int32
    public let pid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fname = UserInput(truncatingIfNeeded: words[0])
        self.ops = Int32(truncatingIfNeeded: words[1])
        self.facs = Int32(truncatingIfNeeded: words[2])
        self.pid = Int32(truncatingIfNeeded: words[3])
    }
}

public struct getlogin_arguments {
    public let namebuf: UserOutput  // char *
    public let namelen: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.namebuf = UserOutput(truncatingIfNeeded: words[0])
        self.namelen = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct setlogin_arguments {
    public let namebuf: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.namebuf = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct acct_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct sigaltstack_arguments {
    public let ss: UserInput  // const struct sigaltstack *
    public let oss: UserOutput  // struct sigaltstack *
    public init(_ words: borrowing SyscallWords) {
        self.ss = UserInput(truncatingIfNeeded: words[0])
        self.oss = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct ioctl_arguments {
    public let fd: Int32
    public let com: UInt
    public let data: UserInOut  // char *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.com = UInt(truncatingIfNeeded: words[1])
        self.data = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct reboot_arguments {
    public let opt: Int32
    public init(_ words: borrowing SyscallWords) {
        self.opt = Int32(truncatingIfNeeded: words[0])
    }
}

public struct revoke_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct symlink_arguments {
    public let path: UserInput  // const char *
    public let link: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.link = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct readlink_arguments {
    public let path: UserInput  // const char *
    public let buf: UserOutput  // char *
    public let count: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
        self.count = UInt(truncatingIfNeeded: words[2])
    }
}

public struct execve_arguments {
    public let fname: UserInput  // const char *
    public let argv: UserInput  // char **
    public let envv: UserInput  // char **
    public init(_ words: borrowing SyscallWords) {
        self.fname = UserInput(truncatingIfNeeded: words[0])
        self.argv = UserInput(truncatingIfNeeded: words[1])
        self.envv = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct umask_arguments {
    public let newmask: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.newmask = mode_t(truncatingIfNeeded: words[0])
    }
}

public struct chroot_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct msync_arguments {
    public let addr: UserInput  // void *
    public let len: UInt
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct munmap_arguments {
    public let addr: UserInput  // void *
    public let len: UInt
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
    }
}

public struct mprotect_arguments {
    public let addr: UserInput  // void *
    public let len: UInt
    public let prot: Int32
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
        self.prot = Int32(truncatingIfNeeded: words[2])
    }
}

public struct madvise_arguments {
    public let addr: UserInput  // void *
    public let len: UInt
    public let behav: Int32
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
        self.behav = Int32(truncatingIfNeeded: words[2])
    }
}

public struct mincore_arguments {
    public let addr: UserInput  // const void *
    public let len: UInt
    public let vec: UserOutput  // char *
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
        self.vec = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct freebsd14_getgroups_arguments {
    public let gidsetsize: Int32
    public let gidset: UserOutput  // gid_t *
    public init(_ words: borrowing SyscallWords) {
        self.gidsetsize = Int32(truncatingIfNeeded: words[0])
        self.gidset = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct freebsd14_setgroups_arguments {
    public let gidsetsize: Int32
    public let gidset: UserInput  // const gid_t *
    public init(_ words: borrowing SyscallWords) {
        self.gidsetsize = Int32(truncatingIfNeeded: words[0])
        self.gidset = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct setpgid_arguments {
    public let pid: Int32
    public let pgid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.pid = Int32(truncatingIfNeeded: words[0])
        self.pgid = Int32(truncatingIfNeeded: words[1])
    }
}

public struct setitimer_arguments {
    public let which: Int32
    public let itv: UserInput  // const struct itimerval *
    public let oitv: UserOutput  // struct itimerval *
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.itv = UserInput(truncatingIfNeeded: words[1])
        self.oitv = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct swapon_arguments {
    public let name: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.name = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct getitimer_arguments {
    public let which: Int32
    public let itv: UserOutput  // struct itimerval *
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.itv = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct dup2_arguments {
    public let from: UInt32
    public let to: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.from = UInt32(truncatingIfNeeded: words[0])
        self.to = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct fcntl_arguments {
    public let fd: Int32
    public let cmd: Int32
    public let arg: Int
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.arg = Int(truncatingIfNeeded: words[2])
    }
}

public struct select_arguments {
    public let nd: Int32
    public let `in`: UserInOut  // fd_set *
    public let ou: UserInOut  // fd_set *
    public let ex: UserInOut  // fd_set *
    public let tv: UserInput  // struct timeval *
    public init(_ words: borrowing SyscallWords) {
        self.nd = Int32(truncatingIfNeeded: words[0])
        self.in = UserInOut(truncatingIfNeeded: words[1])
        self.ou = UserInOut(truncatingIfNeeded: words[2])
        self.ex = UserInOut(truncatingIfNeeded: words[3])
        self.tv = UserInput(truncatingIfNeeded: words[4])
    }
}

public struct fsync_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct setpriority_arguments {
    public let which: Int32
    public let who: Int32
    public let prio: Int32
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.who = Int32(truncatingIfNeeded: words[1])
        self.prio = Int32(truncatingIfNeeded: words[2])
    }
}

public struct socket_arguments {
    public let domain: Int32
    public let type: Int32
    public let `protocol`: Int32
    public init(_ words: borrowing SyscallWords) {
        self.domain = Int32(truncatingIfNeeded: words[0])
        self.type = Int32(truncatingIfNeeded: words[1])
        self.protocol = Int32(truncatingIfNeeded: words[2])
    }
}

public struct connect_arguments {
    public let s: Int32
    public let name: UserInput  // const struct sockaddr *
    public let namelen: __socklen_t
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.name = UserInput(truncatingIfNeeded: words[1])
        self.namelen = __socklen_t(truncatingIfNeeded: words[2])
    }
}

public struct getpriority_arguments {
    public let which: Int32
    public let who: Int32
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.who = Int32(truncatingIfNeeded: words[1])
    }
}

public struct bind_arguments {
    public let s: Int32
    public let name: UserInput  // const struct sockaddr *
    public let namelen: __socklen_t
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.name = UserInput(truncatingIfNeeded: words[1])
        self.namelen = __socklen_t(truncatingIfNeeded: words[2])
    }
}

public struct setsockopt_arguments {
    public let s: Int32
    public let level: Int32
    public let name: Int32
    public let val: UserInput  // const void *
    public let valsize: __socklen_t
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.level = Int32(truncatingIfNeeded: words[1])
        self.name = Int32(truncatingIfNeeded: words[2])
        self.val = UserInput(truncatingIfNeeded: words[3])
        self.valsize = __socklen_t(truncatingIfNeeded: words[4])
    }
}

public struct listen_arguments {
    public let s: Int32
    public let backlog: Int32
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.backlog = Int32(truncatingIfNeeded: words[1])
    }
}

public struct gettimeofday_arguments {
    public let tp: UserOutput  // struct timeval *
    public let tzp: UserOutput  // struct timezone *
    public init(_ words: borrowing SyscallWords) {
        self.tp = UserOutput(truncatingIfNeeded: words[0])
        self.tzp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct getrusage_arguments {
    public let who: Int32
    public let rusage: UserOutput  // struct rusage *
    public init(_ words: borrowing SyscallWords) {
        self.who = Int32(truncatingIfNeeded: words[0])
        self.rusage = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct getsockopt_arguments {
    public let s: Int32
    public let level: Int32
    public let name: Int32
    public let val: UserOutput  // void *
    public let avalsize: UserInOut  // __socklen_t *
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.level = Int32(truncatingIfNeeded: words[1])
        self.name = Int32(truncatingIfNeeded: words[2])
        self.val = UserOutput(truncatingIfNeeded: words[3])
        self.avalsize = UserInOut(truncatingIfNeeded: words[4])
    }
}

public struct readv_arguments {
    public let fd: Int32
    public let iovp: UserInput  // const struct iovec *
    public let iovcnt: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.iovp = UserInput(truncatingIfNeeded: words[1])
        self.iovcnt = UInt32(truncatingIfNeeded: words[2])
    }
}

public struct writev_arguments {
    public let fd: Int32
    public let iovp: UserInput  // const struct iovec *
    public let iovcnt: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.iovp = UserInput(truncatingIfNeeded: words[1])
        self.iovcnt = UInt32(truncatingIfNeeded: words[2])
    }
}

public struct settimeofday_arguments {
    public let tv: UserInput  // const struct timeval *
    public let tzp: UserInput  // const struct timezone *
    public init(_ words: borrowing SyscallWords) {
        self.tv = UserInput(truncatingIfNeeded: words[0])
        self.tzp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct fchown_arguments {
    public let fd: Int32
    public let uid: Int32
    public let gid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.uid = Int32(truncatingIfNeeded: words[1])
        self.gid = Int32(truncatingIfNeeded: words[2])
    }
}

public struct fchmod_arguments {
    public let fd: Int32
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.mode = mode_t(truncatingIfNeeded: words[1])
    }
}

public struct setreuid_arguments {
    public let ruid: Int32
    public let euid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.ruid = Int32(truncatingIfNeeded: words[0])
        self.euid = Int32(truncatingIfNeeded: words[1])
    }
}

public struct setregid_arguments {
    public let rgid: Int32
    public let egid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.rgid = Int32(truncatingIfNeeded: words[0])
        self.egid = Int32(truncatingIfNeeded: words[1])
    }
}

public struct rename_arguments {
    public let from: UserInput  // const char *
    public let to: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.from = UserInput(truncatingIfNeeded: words[0])
        self.to = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct flock_arguments {
    public let fd: Int32
    public let how: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.how = Int32(truncatingIfNeeded: words[1])
    }
}

public struct mkfifo_arguments {
    public let path: UserInput  // const char *
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.mode = mode_t(truncatingIfNeeded: words[1])
    }
}

public struct sendto_arguments {
    public let s: Int32
    public let buf: UserInput  // const void *
    public let len: UInt
    public let flags: Int32
    public let to: UserInput  // const struct sockaddr *
    public let tolen: __socklen_t
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.buf = UserInput(truncatingIfNeeded: words[1])
        self.len = UInt(truncatingIfNeeded: words[2])
        self.flags = Int32(truncatingIfNeeded: words[3])
        self.to = UserInput(truncatingIfNeeded: words[4])
        self.tolen = __socklen_t(truncatingIfNeeded: words[5])
    }
}

public struct shutdown_arguments {
    public let s: Int32
    public let how: Int32
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.how = Int32(truncatingIfNeeded: words[1])
    }
}

public struct socketpair_arguments {
    public let domain: Int32
    public let type: Int32
    public let `protocol`: Int32
    public let rsv: UserOutput  // int *
    public init(_ words: borrowing SyscallWords) {
        self.domain = Int32(truncatingIfNeeded: words[0])
        self.type = Int32(truncatingIfNeeded: words[1])
        self.protocol = Int32(truncatingIfNeeded: words[2])
        self.rsv = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct mkdir_arguments {
    public let path: UserInput  // const char *
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.mode = mode_t(truncatingIfNeeded: words[1])
    }
}

public struct rmdir_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct utimes_arguments {
    public let path: UserInput  // const char *
    public let tptr: UserInput  // const struct timeval *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.tptr = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct adjtime_arguments {
    public let delta: UserInput  // const struct timeval *
    public let olddelta: UserOutput  // struct timeval *
    public init(_ words: borrowing SyscallWords) {
        self.delta = UserInput(truncatingIfNeeded: words[0])
        self.olddelta = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct quotactl_arguments {
    public let path: UserInput  // const char *
    public let cmd: Int32
    public let uid: Int32
    public let arg: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.uid = Int32(truncatingIfNeeded: words[2])
        self.arg = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct nlm_syscall_arguments {
    public let debug_level: Int32
    public let grace_period: Int32
    public let addr_count: Int32
    public let addrs: UserInput  // char **
    public init(_ words: borrowing SyscallWords) {
        self.debug_level = Int32(truncatingIfNeeded: words[0])
        self.grace_period = Int32(truncatingIfNeeded: words[1])
        self.addr_count = Int32(truncatingIfNeeded: words[2])
        self.addrs = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct nfssvc_arguments {
    public let flag: Int32
    public let argp: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.flag = Int32(truncatingIfNeeded: words[0])
        self.argp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct lgetfh_arguments {
    public let fname: UserInput  // const char *
    public let fhp: UserOutput  // struct fhandle *
    public init(_ words: borrowing SyscallWords) {
        self.fname = UserInput(truncatingIfNeeded: words[0])
        self.fhp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct getfh_arguments {
    public let fname: UserInput  // const char *
    public let fhp: UserOutput  // struct fhandle *
    public init(_ words: borrowing SyscallWords) {
        self.fname = UserInput(truncatingIfNeeded: words[0])
        self.fhp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct sysarch_arguments {
    public let op: Int32
    public let parms: UserInput  // char *
    public init(_ words: borrowing SyscallWords) {
        self.op = Int32(truncatingIfNeeded: words[0])
        self.parms = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct rtprio_arguments {
    public let function: Int32
    public let pid: pid_t
    public let rtp: UserInOut  // struct rtprio *
    public init(_ words: borrowing SyscallWords) {
        self.function = Int32(truncatingIfNeeded: words[0])
        self.pid = pid_t(truncatingIfNeeded: words[1])
        self.rtp = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct semsys_arguments {
    public let which: Int32
    public let a2: Int32
    public let a3: Int32
    public let a4: Int32
    public let a5: Int32
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.a2 = Int32(truncatingIfNeeded: words[1])
        self.a3 = Int32(truncatingIfNeeded: words[2])
        self.a4 = Int32(truncatingIfNeeded: words[3])
        self.a5 = Int32(truncatingIfNeeded: words[4])
    }
}

public struct msgsys_arguments {
    public let which: Int32
    public let a2: Int32
    public let a3: Int32
    public let a4: Int32
    public let a5: Int32
    public let a6: Int32
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.a2 = Int32(truncatingIfNeeded: words[1])
        self.a3 = Int32(truncatingIfNeeded: words[2])
        self.a4 = Int32(truncatingIfNeeded: words[3])
        self.a5 = Int32(truncatingIfNeeded: words[4])
        self.a6 = Int32(truncatingIfNeeded: words[5])
    }
}

public struct shmsys_arguments {
    public let which: Int32
    public let a2: Int32
    public let a3: Int32
    public let a4: Int32
    public init(_ words: borrowing SyscallWords) {
        self.which = Int32(truncatingIfNeeded: words[0])
        self.a2 = Int32(truncatingIfNeeded: words[1])
        self.a3 = Int32(truncatingIfNeeded: words[2])
        self.a4 = Int32(truncatingIfNeeded: words[3])
    }
}

public struct setfib_arguments {
    public let fibnum: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fibnum = Int32(truncatingIfNeeded: words[0])
    }
}

public struct ntp_adjtime_arguments {
    public let tp: UserInOut  // struct timex *
    public init(_ words: borrowing SyscallWords) {
        self.tp = UserInOut(truncatingIfNeeded: words[0])
    }
}

public struct setgid_arguments {
    public let gid: gid_t
    public init(_ words: borrowing SyscallWords) {
        self.gid = gid_t(truncatingIfNeeded: words[0])
    }
}

public struct setegid_arguments {
    public let egid: gid_t
    public init(_ words: borrowing SyscallWords) {
        self.egid = gid_t(truncatingIfNeeded: words[0])
    }
}

public struct seteuid_arguments {
    public let euid: uid_t
    public init(_ words: borrowing SyscallWords) {
        self.euid = uid_t(truncatingIfNeeded: words[0])
    }
}

public struct pathconf_arguments {
    public let path: UserInput  // const char *
    public let name: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.name = Int32(truncatingIfNeeded: words[1])
    }
}

public struct fpathconf_arguments {
    public let fd: Int32
    public let name: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.name = Int32(truncatingIfNeeded: words[1])
    }
}

public struct getrlimit_arguments {
    public let which: UInt32
    public let rlp: UserOutput  // struct rlimit *
    public init(_ words: borrowing SyscallWords) {
        self.which = UInt32(truncatingIfNeeded: words[0])
        self.rlp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct setrlimit_arguments {
    public let which: UInt32
    public let rlp: UserInput  // struct rlimit *
    public init(_ words: borrowing SyscallWords) {
        self.which = UInt32(truncatingIfNeeded: words[0])
        self.rlp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __sysctl_arguments {
    public let name: UserInput  // const int *
    public let namelen: UInt32
    public let old: UserOutput  // void *
    public let oldlenp: UserInOut  // size_t *
    public let new: UserInput  // const void *
    public let newlen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.name = UserInput(truncatingIfNeeded: words[0])
        self.namelen = UInt32(truncatingIfNeeded: words[1])
        self.old = UserOutput(truncatingIfNeeded: words[2])
        self.oldlenp = UserInOut(truncatingIfNeeded: words[3])
        self.new = UserInput(truncatingIfNeeded: words[4])
        self.newlen = UInt(truncatingIfNeeded: words[5])
    }
}

public struct mlock_arguments {
    public let addr: UserInput  // const void *
    public let len: UInt
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
    }
}

public struct munlock_arguments {
    public let addr: UserInput  // const void *
    public let len: UInt
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
    }
}

public struct undelete_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct futimes_arguments {
    public let fd: Int32
    public let tptr: UserInput  // const struct timeval *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.tptr = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct getpgid_arguments {
    public let pid: pid_t
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
    }
}

public struct poll_arguments {
    public let fds: UserInOut  // struct pollfd *
    public let nfds: UInt32
    public let timeout: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fds = UserInOut(truncatingIfNeeded: words[0])
        self.nfds = UInt32(truncatingIfNeeded: words[1])
        self.timeout = Int32(truncatingIfNeeded: words[2])
    }
}

public struct semget_arguments {
    public let key: key_t
    public let nsems: Int32
    public let semflg: Int32
    public init(_ words: borrowing SyscallWords) {
        self.key = key_t(truncatingIfNeeded: words[0])
        self.nsems = Int32(truncatingIfNeeded: words[1])
        self.semflg = Int32(truncatingIfNeeded: words[2])
    }
}

public struct semop_arguments {
    public let semid: Int32
    public let sops: UserInput  // struct sembuf *
    public let nsops: UInt
    public init(_ words: borrowing SyscallWords) {
        self.semid = Int32(truncatingIfNeeded: words[0])
        self.sops = UserInput(truncatingIfNeeded: words[1])
        self.nsops = UInt(truncatingIfNeeded: words[2])
    }
}

public struct msgget_arguments {
    public let key: key_t
    public let msgflg: Int32
    public init(_ words: borrowing SyscallWords) {
        self.key = key_t(truncatingIfNeeded: words[0])
        self.msgflg = Int32(truncatingIfNeeded: words[1])
    }
}

public struct msgsnd_arguments {
    public let msqid: Int32
    public let msgp: UserInput  // const void *
    public let msgsz: UInt
    public let msgflg: Int32
    public init(_ words: borrowing SyscallWords) {
        self.msqid = Int32(truncatingIfNeeded: words[0])
        self.msgp = UserInput(truncatingIfNeeded: words[1])
        self.msgsz = UInt(truncatingIfNeeded: words[2])
        self.msgflg = Int32(truncatingIfNeeded: words[3])
    }
}

public struct msgrcv_arguments {
    public let msqid: Int32
    public let msgp: UserOutput  // void *
    public let msgsz: UInt
    public let msgtyp: Int
    public let msgflg: Int32
    public init(_ words: borrowing SyscallWords) {
        self.msqid = Int32(truncatingIfNeeded: words[0])
        self.msgp = UserOutput(truncatingIfNeeded: words[1])
        self.msgsz = UInt(truncatingIfNeeded: words[2])
        self.msgtyp = Int(truncatingIfNeeded: words[3])
        self.msgflg = Int32(truncatingIfNeeded: words[4])
    }
}

public struct shmat_arguments {
    public let shmid: Int32
    public let shmaddr: UserInput  // const void *
    public let shmflg: Int32
    public init(_ words: borrowing SyscallWords) {
        self.shmid = Int32(truncatingIfNeeded: words[0])
        self.shmaddr = UserInput(truncatingIfNeeded: words[1])
        self.shmflg = Int32(truncatingIfNeeded: words[2])
    }
}

public struct shmdt_arguments {
    public let shmaddr: UserInput  // const void *
    public init(_ words: borrowing SyscallWords) {
        self.shmaddr = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct shmget_arguments {
    public let key: key_t
    public let size: UInt
    public let shmflg: Int32
    public init(_ words: borrowing SyscallWords) {
        self.key = key_t(truncatingIfNeeded: words[0])
        self.size = UInt(truncatingIfNeeded: words[1])
        self.shmflg = Int32(truncatingIfNeeded: words[2])
    }
}

public struct clock_gettime_arguments {
    public let clock_id: clockid_t
    public let tp: UserOutput  // struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.clock_id = clockid_t(truncatingIfNeeded: words[0])
        self.tp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct clock_settime_arguments {
    public let clock_id: clockid_t
    public let tp: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.clock_id = clockid_t(truncatingIfNeeded: words[0])
        self.tp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct clock_getres_arguments {
    public let clock_id: clockid_t
    public let tp: UserOutput  // struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.clock_id = clockid_t(truncatingIfNeeded: words[0])
        self.tp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct ktimer_create_arguments {
    public let clock_id: clockid_t
    public let evp: UserInput  // struct sigevent *
    public let timerid: UserOutput  // int *
    public init(_ words: borrowing SyscallWords) {
        self.clock_id = clockid_t(truncatingIfNeeded: words[0])
        self.evp = UserInput(truncatingIfNeeded: words[1])
        self.timerid = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct ktimer_delete_arguments {
    public let timerid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.timerid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct ktimer_settime_arguments {
    public let timerid: Int32
    public let flags: Int32
    public let value: UserInput  // const struct itimerspec *
    public let ovalue: UserOutput  // struct itimerspec *
    public init(_ words: borrowing SyscallWords) {
        self.timerid = Int32(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.value = UserInput(truncatingIfNeeded: words[2])
        self.ovalue = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct ktimer_gettime_arguments {
    public let timerid: Int32
    public let value: UserOutput  // struct itimerspec *
    public init(_ words: borrowing SyscallWords) {
        self.timerid = Int32(truncatingIfNeeded: words[0])
        self.value = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct ktimer_getoverrun_arguments {
    public let timerid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.timerid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct nanosleep_arguments {
    public let rqtp: UserInput  // const struct timespec *
    public let rmtp: UserOutput  // struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.rqtp = UserInput(truncatingIfNeeded: words[0])
        self.rmtp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct ffclock_getcounter_arguments {
    public let ffcount: UserOutput  // ffcounter *
    public init(_ words: borrowing SyscallWords) {
        self.ffcount = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct ffclock_setestimate_arguments {
    public let cest: UserInput  // struct ffclock_estimate *
    public init(_ words: borrowing SyscallWords) {
        self.cest = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct ffclock_getestimate_arguments {
    public let cest: UserOutput  // struct ffclock_estimate *
    public init(_ words: borrowing SyscallWords) {
        self.cest = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct clock_nanosleep_arguments {
    public let clock_id: clockid_t
    public let flags: Int32
    public let rqtp: UserInput  // const struct timespec *
    public let rmtp: UserOutput  // struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.clock_id = clockid_t(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.rqtp = UserInput(truncatingIfNeeded: words[2])
        self.rmtp = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct clock_getcpuclockid2_arguments {
    public let id: id_t
    public let which: Int32
    public let clock_id: UserOutput  // clockid_t *
    public init(_ words: borrowing SyscallWords) {
        self.id = id_t(truncatingIfNeeded: words[0])
        self.which = Int32(truncatingIfNeeded: words[1])
        self.clock_id = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct ntp_gettime_arguments {
    public let ntvp: UserOutput  // struct ntptimeval *
    public init(_ words: borrowing SyscallWords) {
        self.ntvp = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct minherit_arguments {
    public let addr: UserInput  // void *
    public let len: UInt
    public let inherit: Int32
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
        self.inherit = Int32(truncatingIfNeeded: words[2])
    }
}

public struct rfork_arguments {
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.flags = Int32(truncatingIfNeeded: words[0])
    }
}

public struct lchown_arguments {
    public let path: UserInput  // const char *
    public let uid: Int32
    public let gid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.uid = Int32(truncatingIfNeeded: words[1])
        self.gid = Int32(truncatingIfNeeded: words[2])
    }
}

public struct aio_read_arguments {
    public let aiocbp: UserInOut  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInOut(truncatingIfNeeded: words[0])
    }
}

public struct aio_write_arguments {
    public let aiocbp: UserInOut  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInOut(truncatingIfNeeded: words[0])
    }
}

public struct lio_listio_arguments {
    public let mode: Int32
    public let acb_list: UserInOut  // struct aiocb * const *
    public let nent: Int32
    public let sig: UserInput  // struct sigevent *
    public init(_ words: borrowing SyscallWords) {
        self.mode = Int32(truncatingIfNeeded: words[0])
        self.acb_list = UserInOut(truncatingIfNeeded: words[1])
        self.nent = Int32(truncatingIfNeeded: words[2])
        self.sig = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct lchmod_arguments {
    public let path: UserInput  // const char *
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.mode = mode_t(truncatingIfNeeded: words[1])
    }
}

public struct lutimes_arguments {
    public let path: UserInput  // const char *
    public let tptr: UserInput  // const struct timeval *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.tptr = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct preadv_arguments {
    public let fd: Int32
    public let iovp: UserInput  // struct iovec *
    public let iovcnt: UInt32
    public let offset: off_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.iovp = UserInput(truncatingIfNeeded: words[1])
        self.iovcnt = UInt32(truncatingIfNeeded: words[2])
        self.offset = off_t(truncatingIfNeeded: words[3])
    }
}

public struct pwritev_arguments {
    public let fd: Int32
    public let iovp: UserInput  // struct iovec *
    public let iovcnt: UInt32
    public let offset: off_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.iovp = UserInput(truncatingIfNeeded: words[1])
        self.iovcnt = UInt32(truncatingIfNeeded: words[2])
        self.offset = off_t(truncatingIfNeeded: words[3])
    }
}

public struct fhopen_arguments {
    public let u_fhp: UserInput  // const struct fhandle *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.u_fhp = UserInput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct modnext_arguments {
    public let modid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.modid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct modstat_arguments {
    public let modid: Int32
    public let stat: UserOutput  // struct module_stat *
    public init(_ words: borrowing SyscallWords) {
        self.modid = Int32(truncatingIfNeeded: words[0])
        self.stat = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct modfnext_arguments {
    public let modid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.modid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct modfind_arguments {
    public let name: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.name = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct kldload_arguments {
    public let file: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.file = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct kldunload_arguments {
    public let fileid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fileid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct kldfind_arguments {
    public let file: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.file = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct kldnext_arguments {
    public let fileid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fileid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct kldstat_arguments {
    public let fileid: Int32
    public let stat: UserOutput  // struct kld_file_stat *
    public init(_ words: borrowing SyscallWords) {
        self.fileid = Int32(truncatingIfNeeded: words[0])
        self.stat = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct kldfirstmod_arguments {
    public let fileid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fileid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct getsid_arguments {
    public let pid: pid_t
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
    }
}

public struct setresuid_arguments {
    public let ruid: uid_t
    public let euid: uid_t
    public let suid: uid_t
    public init(_ words: borrowing SyscallWords) {
        self.ruid = uid_t(truncatingIfNeeded: words[0])
        self.euid = uid_t(truncatingIfNeeded: words[1])
        self.suid = uid_t(truncatingIfNeeded: words[2])
    }
}

public struct setresgid_arguments {
    public let rgid: gid_t
    public let egid: gid_t
    public let sgid: gid_t
    public init(_ words: borrowing SyscallWords) {
        self.rgid = gid_t(truncatingIfNeeded: words[0])
        self.egid = gid_t(truncatingIfNeeded: words[1])
        self.sgid = gid_t(truncatingIfNeeded: words[2])
    }
}

public struct aio_return_arguments {
    public let aiocbp: UserInOut  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInOut(truncatingIfNeeded: words[0])
    }
}

public struct aio_suspend_arguments {
    public let aiocbp: UserInOut  // const struct aiocb * const *
    public let nent: Int32
    public let timeout: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInOut(truncatingIfNeeded: words[0])
        self.nent = Int32(truncatingIfNeeded: words[1])
        self.timeout = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct aio_cancel_arguments {
    public let fd: Int32
    public let aiocbp: UserInput  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.aiocbp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct aio_error_arguments {
    public let aiocbp: UserInput  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct mlockall_arguments {
    public let how: Int32
    public init(_ words: borrowing SyscallWords) {
        self.how = Int32(truncatingIfNeeded: words[0])
    }
}

public struct __getcwd_arguments {
    public let buf: UserOutput  // char *
    public let buflen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.buf = UserOutput(truncatingIfNeeded: words[0])
        self.buflen = UInt(truncatingIfNeeded: words[1])
    }
}

public struct sched_setparam_arguments {
    public let pid: pid_t
    public let param: UserInput  // const struct sched_param *
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.param = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct sched_getparam_arguments {
    public let pid: pid_t
    public let param: UserOutput  // struct sched_param *
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.param = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct sched_setscheduler_arguments {
    public let pid: pid_t
    public let policy: Int32
    public let param: UserInput  // const struct sched_param *
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.policy = Int32(truncatingIfNeeded: words[1])
        self.param = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct sched_getscheduler_arguments {
    public let pid: pid_t
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
    }
}

public struct sched_get_priority_max_arguments {
    public let policy: Int32
    public init(_ words: borrowing SyscallWords) {
        self.policy = Int32(truncatingIfNeeded: words[0])
    }
}

public struct sched_get_priority_min_arguments {
    public let policy: Int32
    public init(_ words: borrowing SyscallWords) {
        self.policy = Int32(truncatingIfNeeded: words[0])
    }
}

public struct sched_rr_get_interval_arguments {
    public let pid: pid_t
    public let interval: UserOutput  // struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.interval = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct utrace_arguments {
    public let addr: UserInput  // const void *
    public let len: UInt
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
    }
}

public struct kldsym_arguments {
    public let fileid: Int32
    public let cmd: Int32
    public let data: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.fileid = Int32(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.data = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct jail_arguments {
    public let jail: UserInput  // struct jail *
    public init(_ words: borrowing SyscallWords) {
        self.jail = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct nnpfs_syscall_arguments {
    public let operation: Int32
    public let a_pathP: UserAddress  // char *
    public let a_opcode: Int32
    public let a_paramsP: UserAddress  // void *
    public let a_followSymlinks: Int32
    public init(_ words: borrowing SyscallWords) {
        self.operation = Int32(truncatingIfNeeded: words[0])
        self.a_pathP = UserAddress(truncatingIfNeeded: words[1])
        self.a_opcode = Int32(truncatingIfNeeded: words[2])
        self.a_paramsP = UserAddress(truncatingIfNeeded: words[3])
        self.a_followSymlinks = Int32(truncatingIfNeeded: words[4])
    }
}

public struct sigprocmask_arguments {
    public let how: Int32
    public let set: UserInput  // const sigset_t *
    public let oset: UserOutput  // sigset_t *
    public init(_ words: borrowing SyscallWords) {
        self.how = Int32(truncatingIfNeeded: words[0])
        self.set = UserInput(truncatingIfNeeded: words[1])
        self.oset = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct sigsuspend_arguments {
    public let sigmask: UserInput  // const sigset_t *
    public init(_ words: borrowing SyscallWords) {
        self.sigmask = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct sigpending_arguments {
    public let set: UserInput  // sigset_t *
    public init(_ words: borrowing SyscallWords) {
        self.set = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct sigtimedwait_arguments {
    public let set: UserInput  // const sigset_t *
    public let info: UserOutput  // struct __siginfo *
    public let timeout: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.set = UserInput(truncatingIfNeeded: words[0])
        self.info = UserOutput(truncatingIfNeeded: words[1])
        self.timeout = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct sigwaitinfo_arguments {
    public let set: UserInput  // const sigset_t *
    public let info: UserOutput  // struct __siginfo *
    public init(_ words: borrowing SyscallWords) {
        self.set = UserInput(truncatingIfNeeded: words[0])
        self.info = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct __acl_get_file_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public let aclp: UserOutput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_set_file_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public let aclp: UserInput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_get_fd_arguments {
    public let filedes: Int32
    public let type: __acl_type_t
    public let aclp: UserOutput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.filedes = Int32(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_set_fd_arguments {
    public let filedes: Int32
    public let type: __acl_type_t
    public let aclp: UserInput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.filedes = Int32(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_delete_file_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
    }
}

public struct __acl_delete_fd_arguments {
    public let filedes: Int32
    public let type: __acl_type_t
    public init(_ words: borrowing SyscallWords) {
        self.filedes = Int32(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
    }
}

public struct __acl_aclcheck_file_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public let aclp: UserInput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_aclcheck_fd_arguments {
    public let filedes: Int32
    public let type: __acl_type_t
    public let aclp: UserInput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.filedes = Int32(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct extattrctl_arguments {
    public let path: UserInput  // const char *
    public let cmd: Int32
    public let filename: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.filename = UserInput(truncatingIfNeeded: words[2])
        self.attrnamespace = Int32(truncatingIfNeeded: words[3])
        self.attrname = UserInput(truncatingIfNeeded: words[4])
    }
}

public struct extattr_set_file_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public let data: UserInput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
        self.data = UserInput(truncatingIfNeeded: words[3])
        self.nbytes = UInt(truncatingIfNeeded: words[4])
    }
}

public struct extattr_get_file_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public let data: UserOutput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
        self.data = UserOutput(truncatingIfNeeded: words[3])
        self.nbytes = UInt(truncatingIfNeeded: words[4])
    }
}

public struct extattr_delete_file_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct aio_waitcomplete_arguments {
    public let aiocbp: UserAddress  // _Outptr_result_maybenull_ struct aiocb **
    public let timeout: UserInput  // struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserAddress(truncatingIfNeeded: words[0])
        self.timeout = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct getresuid_arguments {
    public let ruid: UserOutput  // uid_t *
    public let euid: UserOutput  // uid_t *
    public let suid: UserOutput  // uid_t *
    public init(_ words: borrowing SyscallWords) {
        self.ruid = UserOutput(truncatingIfNeeded: words[0])
        self.euid = UserOutput(truncatingIfNeeded: words[1])
        self.suid = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct getresgid_arguments {
    public let rgid: UserOutput  // gid_t *
    public let egid: UserOutput  // gid_t *
    public let sgid: UserOutput  // gid_t *
    public init(_ words: borrowing SyscallWords) {
        self.rgid = UserOutput(truncatingIfNeeded: words[0])
        self.egid = UserOutput(truncatingIfNeeded: words[1])
        self.sgid = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct extattr_set_fd_arguments {
    public let fd: Int32
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public let data: UserInput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
        self.data = UserInput(truncatingIfNeeded: words[3])
        self.nbytes = UInt(truncatingIfNeeded: words[4])
    }
}

public struct extattr_get_fd_arguments {
    public let fd: Int32
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public let data: UserOutput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
        self.data = UserOutput(truncatingIfNeeded: words[3])
        self.nbytes = UInt(truncatingIfNeeded: words[4])
    }
}

public struct extattr_delete_fd_arguments {
    public let fd: Int32
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct __setugid_arguments {
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.flag = Int32(truncatingIfNeeded: words[0])
    }
}

public struct eaccess_arguments {
    public let path: UserInput  // const char *
    public let amode: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.amode = Int32(truncatingIfNeeded: words[1])
    }
}

public struct afs3_syscall_arguments {
    public let syscall: Int
    public let parm1: Int
    public let parm2: Int
    public let parm3: Int
    public let parm4: Int
    public let parm5: Int
    public let parm6: Int
    public init(_ words: borrowing SyscallWords) {
        self.syscall = Int(truncatingIfNeeded: words[0])
        self.parm1 = Int(truncatingIfNeeded: words[1])
        self.parm2 = Int(truncatingIfNeeded: words[2])
        self.parm3 = Int(truncatingIfNeeded: words[3])
        self.parm4 = Int(truncatingIfNeeded: words[4])
        self.parm5 = Int(truncatingIfNeeded: words[5])
        self.parm6 = Int(truncatingIfNeeded: words[6])
    }
}

public struct nmount_arguments {
    public let iovp: UserInput  // struct iovec *
    public let iovcnt: UInt32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.iovp = UserInput(truncatingIfNeeded: words[0])
        self.iovcnt = UInt32(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct __mac_get_proc_arguments {
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.mac_p = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct __mac_set_proc_arguments {
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.mac_p = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct __mac_get_fd_arguments {
    public let fd: Int32
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __mac_get_file_arguments {
    public let path_p: UserInput  // const char *
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.path_p = UserInput(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __mac_set_fd_arguments {
    public let fd: Int32
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __mac_set_file_arguments {
    public let path_p: UserInput  // const char *
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.path_p = UserInput(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct kenv_arguments {
    public let what: Int32
    public let name: UserInput  // const char *
    public let value: UserInOut  // char *
    public let len: Int32
    public init(_ words: borrowing SyscallWords) {
        self.what = Int32(truncatingIfNeeded: words[0])
        self.name = UserInput(truncatingIfNeeded: words[1])
        self.value = UserInOut(truncatingIfNeeded: words[2])
        self.len = Int32(truncatingIfNeeded: words[3])
    }
}

public struct lchflags_arguments {
    public let path: UserInput  // const char *
    public let flags: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.flags = UInt(truncatingIfNeeded: words[1])
    }
}

public struct uuidgen_arguments {
    public let store: UserOutput  // struct uuid *
    public let count: Int32
    public init(_ words: borrowing SyscallWords) {
        self.store = UserOutput(truncatingIfNeeded: words[0])
        self.count = Int32(truncatingIfNeeded: words[1])
    }
}

public struct sendfile_arguments {
    public let fd: Int32
    public let s: Int32
    public let offset: off_t
    public let nbytes: UInt
    public let hdtr: UserInput  // struct sf_hdtr *
    public let sbytes: UserOutput  // off_t *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.s = Int32(truncatingIfNeeded: words[1])
        self.offset = off_t(truncatingIfNeeded: words[2])
        self.nbytes = UInt(truncatingIfNeeded: words[3])
        self.hdtr = UserInput(truncatingIfNeeded: words[4])
        self.sbytes = UserOutput(truncatingIfNeeded: words[5])
        self.flags = Int32(truncatingIfNeeded: words[6])
    }
}

public struct mac_syscall_arguments {
    public let policy: UserInput  // const char *
    public let call: Int32
    public let arg: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.policy = UserInput(truncatingIfNeeded: words[0])
        self.call = Int32(truncatingIfNeeded: words[1])
        self.arg = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct ksem_close_arguments {
    public let id: semid_t
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
    }
}

public struct ksem_post_arguments {
    public let id: semid_t
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
    }
}

public struct ksem_wait_arguments {
    public let id: semid_t
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
    }
}

public struct ksem_trywait_arguments {
    public let id: semid_t
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
    }
}

public struct ksem_init_arguments {
    public let idp: UserOutput  // semid_t *
    public let value: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.idp = UserOutput(truncatingIfNeeded: words[0])
        self.value = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct ksem_open_arguments {
    public let idp: UserOutput  // semid_t *
    public let name: UserInput  // const char *
    public let oflag: Int32
    public let mode: mode_t
    public let value: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.idp = UserOutput(truncatingIfNeeded: words[0])
        self.name = UserInput(truncatingIfNeeded: words[1])
        self.oflag = Int32(truncatingIfNeeded: words[2])
        self.mode = mode_t(truncatingIfNeeded: words[3])
        self.value = UInt32(truncatingIfNeeded: words[4])
    }
}

public struct ksem_unlink_arguments {
    public let name: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.name = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct ksem_getvalue_arguments {
    public let id: semid_t
    public let val: UserOutput  // int *
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
        self.val = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct ksem_destroy_arguments {
    public let id: semid_t
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
    }
}

public struct __mac_get_pid_arguments {
    public let pid: pid_t
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __mac_get_link_arguments {
    public let path_p: UserInput  // const char *
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.path_p = UserInput(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __mac_set_link_arguments {
    public let path_p: UserInput  // const char *
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.path_p = UserInput(truncatingIfNeeded: words[0])
        self.mac_p = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct extattr_set_link_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public let data: UserInput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
        self.data = UserInput(truncatingIfNeeded: words[3])
        self.nbytes = UInt(truncatingIfNeeded: words[4])
    }
}

public struct extattr_get_link_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public let data: UserOutput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
        self.data = UserOutput(truncatingIfNeeded: words[3])
        self.nbytes = UInt(truncatingIfNeeded: words[4])
    }
}

public struct extattr_delete_link_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let attrname: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.attrname = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct __mac_execve_arguments {
    public let fname: UserInput  // const char *
    public let argv: UserInput  // char **
    public let envv: UserInput  // char **
    public let mac_p: UserInput  // struct mac *
    public init(_ words: borrowing SyscallWords) {
        self.fname = UserInput(truncatingIfNeeded: words[0])
        self.argv = UserInput(truncatingIfNeeded: words[1])
        self.envv = UserInput(truncatingIfNeeded: words[2])
        self.mac_p = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct sigaction_arguments {
    public let sig: Int32
    public let act: UserInput  // const struct sigaction *
    public let oact: UserOutput  // struct sigaction *
    public init(_ words: borrowing SyscallWords) {
        self.sig = Int32(truncatingIfNeeded: words[0])
        self.act = UserInput(truncatingIfNeeded: words[1])
        self.oact = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct sigreturn_arguments {
    public let sigcntxp: UserInput  // const struct __ucontext *
    public init(_ words: borrowing SyscallWords) {
        self.sigcntxp = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct getcontext_arguments {
    public let ucp: UserOutput  // struct __ucontext *
    public init(_ words: borrowing SyscallWords) {
        self.ucp = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct setcontext_arguments {
    public let ucp: UserInput  // const struct __ucontext *
    public init(_ words: borrowing SyscallWords) {
        self.ucp = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct swapcontext_arguments {
    public let oucp: UserOutput  // struct __ucontext *
    public let ucp: UserInput  // const struct __ucontext *
    public init(_ words: borrowing SyscallWords) {
        self.oucp = UserOutput(truncatingIfNeeded: words[0])
        self.ucp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct __acl_get_link_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public let aclp: UserOutput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_set_link_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public let aclp: UserInput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct __acl_delete_link_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
    }
}

public struct __acl_aclcheck_link_arguments {
    public let path: UserInput  // const char *
    public let type: __acl_type_t
    public let aclp: UserInput  // struct acl *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.type = __acl_type_t(truncatingIfNeeded: words[1])
        self.aclp = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct sigwait_arguments {
    public let set: UserInput  // const sigset_t *
    public let sig: UserOutput  // int *
    public init(_ words: borrowing SyscallWords) {
        self.set = UserInput(truncatingIfNeeded: words[0])
        self.sig = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct thr_create_arguments {
    public let ctx: UserInput  // ucontext_t *
    public let id: UserOutput  // long *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.ctx = UserInput(truncatingIfNeeded: words[0])
        self.id = UserOutput(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct thr_exit_arguments {
    public let state: UserOutput  // long *
    public init(_ words: borrowing SyscallWords) {
        self.state = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct thr_self_arguments {
    public let id: UserOutput  // long *
    public init(_ words: borrowing SyscallWords) {
        self.id = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct thr_kill_arguments {
    public let id: Int
    public let sig: Int32
    public init(_ words: borrowing SyscallWords) {
        self.id = Int(truncatingIfNeeded: words[0])
        self.sig = Int32(truncatingIfNeeded: words[1])
    }
}

public struct jail_attach_arguments {
    public let jid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.jid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct extattr_list_fd_arguments {
    public let fd: Int32
    public let attrnamespace: Int32
    public let data: UserOutput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.data = UserOutput(truncatingIfNeeded: words[2])
        self.nbytes = UInt(truncatingIfNeeded: words[3])
    }
}

public struct extattr_list_file_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let data: UserOutput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.data = UserOutput(truncatingIfNeeded: words[2])
        self.nbytes = UInt(truncatingIfNeeded: words[3])
    }
}

public struct extattr_list_link_arguments {
    public let path: UserInput  // const char *
    public let attrnamespace: Int32
    public let data: UserOutput  // void *
    public let nbytes: UInt
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.attrnamespace = Int32(truncatingIfNeeded: words[1])
        self.data = UserOutput(truncatingIfNeeded: words[2])
        self.nbytes = UInt(truncatingIfNeeded: words[3])
    }
}

public struct ksem_timedwait_arguments {
    public let id: semid_t
    public let abstime: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.id = semid_t(truncatingIfNeeded: words[0])
        self.abstime = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct thr_suspend_arguments {
    public let timeout: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.timeout = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct thr_wake_arguments {
    public let id: Int
    public init(_ words: borrowing SyscallWords) {
        self.id = Int(truncatingIfNeeded: words[0])
    }
}

public struct kldunloadf_arguments {
    public let fileid: Int32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fileid = Int32(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct audit_arguments {
    public let record: UserInput  // const void *
    public let length: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.record = UserInput(truncatingIfNeeded: words[0])
        self.length = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct auditon_arguments {
    public let cmd: Int32
    public let data: UserInput  // void *
    public let length: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.cmd = Int32(truncatingIfNeeded: words[0])
        self.data = UserInput(truncatingIfNeeded: words[1])
        self.length = UInt32(truncatingIfNeeded: words[2])
    }
}

public struct getauid_arguments {
    public let auid: UserOutput  // uid_t *
    public init(_ words: borrowing SyscallWords) {
        self.auid = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct setauid_arguments {
    public let auid: UserInput  // uid_t *
    public init(_ words: borrowing SyscallWords) {
        self.auid = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct getaudit_arguments {
    public let auditinfo: UserOutput  // struct auditinfo *
    public init(_ words: borrowing SyscallWords) {
        self.auditinfo = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct setaudit_arguments {
    public let auditinfo: UserInput  // struct auditinfo *
    public init(_ words: borrowing SyscallWords) {
        self.auditinfo = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct getaudit_addr_arguments {
    public let auditinfo_addr: UserOutput  // struct auditinfo_addr *
    public let length: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.auditinfo_addr = UserOutput(truncatingIfNeeded: words[0])
        self.length = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct setaudit_addr_arguments {
    public let auditinfo_addr: UserInput  // struct auditinfo_addr *
    public let length: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.auditinfo_addr = UserInput(truncatingIfNeeded: words[0])
        self.length = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct auditctl_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct _umtx_op_arguments {
    public let obj: UserInOut  // void *
    public let op: Int32
    public let val: UInt
    public let uaddr1: UserInput  // void *
    public let uaddr2: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.obj = UserInOut(truncatingIfNeeded: words[0])
        self.op = Int32(truncatingIfNeeded: words[1])
        self.val = UInt(truncatingIfNeeded: words[2])
        self.uaddr1 = UserInput(truncatingIfNeeded: words[3])
        self.uaddr2 = UserInput(truncatingIfNeeded: words[4])
    }
}

public struct thr_new_arguments {
    public let param: UserInput  // struct thr_param *
    public let param_size: Int32
    public init(_ words: borrowing SyscallWords) {
        self.param = UserInput(truncatingIfNeeded: words[0])
        self.param_size = Int32(truncatingIfNeeded: words[1])
    }
}

public struct sigqueue_arguments {
    public let pid: pid_t
    public let signum: Int32
    public let value: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.signum = Int32(truncatingIfNeeded: words[1])
        self.value = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct kmq_open_arguments {
    public let path: UserInput  // const char *
    public let flags: Int32
    public let mode: mode_t
    public let attr: UserInput  // const struct mq_attr *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
        self.attr = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct kmq_setattr_arguments {
    public let mqd: Int32
    public let attr: UserInput  // const struct mq_attr *
    public let oattr: UserOutput  // struct mq_attr *
    public init(_ words: borrowing SyscallWords) {
        self.mqd = Int32(truncatingIfNeeded: words[0])
        self.attr = UserInput(truncatingIfNeeded: words[1])
        self.oattr = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct kmq_timedreceive_arguments {
    public let mqd: Int32
    public let msg_ptr: UserOutput  // char *
    public let msg_len: UInt
    public let msg_prio: UserOutput  // unsigned *
    public let abs_timeout: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.mqd = Int32(truncatingIfNeeded: words[0])
        self.msg_ptr = UserOutput(truncatingIfNeeded: words[1])
        self.msg_len = UInt(truncatingIfNeeded: words[2])
        self.msg_prio = UserOutput(truncatingIfNeeded: words[3])
        self.abs_timeout = UserInput(truncatingIfNeeded: words[4])
    }
}

public struct kmq_timedsend_arguments {
    public let mqd: Int32
    public let msg_ptr: UserInput  // const char *
    public let msg_len: UInt
    public let msg_prio: UInt32
    public let abs_timeout: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.mqd = Int32(truncatingIfNeeded: words[0])
        self.msg_ptr = UserInput(truncatingIfNeeded: words[1])
        self.msg_len = UInt(truncatingIfNeeded: words[2])
        self.msg_prio = UInt32(truncatingIfNeeded: words[3])
        self.abs_timeout = UserInput(truncatingIfNeeded: words[4])
    }
}

public struct kmq_notify_arguments {
    public let mqd: Int32
    public let sigev: UserInput  // const struct sigevent *
    public init(_ words: borrowing SyscallWords) {
        self.mqd = Int32(truncatingIfNeeded: words[0])
        self.sigev = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct kmq_unlink_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct abort2_arguments {
    public let why: UserInput  // const char *
    public let nargs: Int32
    public let args: UserInput  // void **
    public init(_ words: borrowing SyscallWords) {
        self.why = UserInput(truncatingIfNeeded: words[0])
        self.nargs = Int32(truncatingIfNeeded: words[1])
        self.args = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct thr_set_name_arguments {
    public let id: Int
    public let name: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.id = Int(truncatingIfNeeded: words[0])
        self.name = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct aio_fsync_arguments {
    public let op: Int32
    public let aiocbp: UserInput  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.op = Int32(truncatingIfNeeded: words[0])
        self.aiocbp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct rtprio_thread_arguments {
    public let function: Int32
    public let lwpid: lwpid_t
    public let rtp: UserInOut  // struct rtprio *
    public init(_ words: borrowing SyscallWords) {
        self.function = Int32(truncatingIfNeeded: words[0])
        self.lwpid = lwpid_t(truncatingIfNeeded: words[1])
        self.rtp = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct sctp_peeloff_arguments {
    public let sd: Int32
    public let name: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.sd = Int32(truncatingIfNeeded: words[0])
        self.name = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct sctp_generic_sendmsg_arguments {
    public let sd: Int32
    public let msg: UserInput  // void *
    public let mlen: Int32
    public let to: UserInput  // const struct sockaddr *
    public let tolen: __socklen_t
    public let sinfo: UserInput  // struct sctp_sndrcvinfo *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.sd = Int32(truncatingIfNeeded: words[0])
        self.msg = UserInput(truncatingIfNeeded: words[1])
        self.mlen = Int32(truncatingIfNeeded: words[2])
        self.to = UserInput(truncatingIfNeeded: words[3])
        self.tolen = __socklen_t(truncatingIfNeeded: words[4])
        self.sinfo = UserInput(truncatingIfNeeded: words[5])
        self.flags = Int32(truncatingIfNeeded: words[6])
    }
}

public struct sctp_generic_sendmsg_iov_arguments {
    public let sd: Int32
    public let iov: UserInput  // struct iovec *
    public let iovlen: Int32
    public let to: UserInput  // const struct sockaddr *
    public let tolen: __socklen_t
    public let sinfo: UserInput  // struct sctp_sndrcvinfo *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.sd = Int32(truncatingIfNeeded: words[0])
        self.iov = UserInput(truncatingIfNeeded: words[1])
        self.iovlen = Int32(truncatingIfNeeded: words[2])
        self.to = UserInput(truncatingIfNeeded: words[3])
        self.tolen = __socklen_t(truncatingIfNeeded: words[4])
        self.sinfo = UserInput(truncatingIfNeeded: words[5])
        self.flags = Int32(truncatingIfNeeded: words[6])
    }
}

public struct sctp_generic_recvmsg_arguments {
    public let sd: Int32
    public let iov: UserInput  // struct iovec *
    public let iovlen: Int32
    public let from: UserOutput  // struct sockaddr *
    public let fromlenaddr: UserOutput  // __socklen_t *
    public let sinfo: UserInput  // struct sctp_sndrcvinfo *
    public let msg_flags: UserOutput  // int *
    public init(_ words: borrowing SyscallWords) {
        self.sd = Int32(truncatingIfNeeded: words[0])
        self.iov = UserInput(truncatingIfNeeded: words[1])
        self.iovlen = Int32(truncatingIfNeeded: words[2])
        self.from = UserOutput(truncatingIfNeeded: words[3])
        self.fromlenaddr = UserOutput(truncatingIfNeeded: words[4])
        self.sinfo = UserInput(truncatingIfNeeded: words[5])
        self.msg_flags = UserOutput(truncatingIfNeeded: words[6])
    }
}

public struct pread_arguments {
    public let fd: Int32
    public let buf: UserOutput  // void *
    public let nbyte: UInt
    public let offset: off_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
        self.nbyte = UInt(truncatingIfNeeded: words[2])
        self.offset = off_t(truncatingIfNeeded: words[3])
    }
}

public struct pwrite_arguments {
    public let fd: Int32
    public let buf: UserInput  // const void *
    public let nbyte: UInt
    public let offset: off_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.buf = UserInput(truncatingIfNeeded: words[1])
        self.nbyte = UInt(truncatingIfNeeded: words[2])
        self.offset = off_t(truncatingIfNeeded: words[3])
    }
}

public struct mmap_arguments {
    public let addr: UserInput  // void *
    public let len: UInt
    public let prot: Int32
    public let flags: Int32
    public let fd: Int32
    public let pos: off_t
    public init(_ words: borrowing SyscallWords) {
        self.addr = UserInput(truncatingIfNeeded: words[0])
        self.len = UInt(truncatingIfNeeded: words[1])
        self.prot = Int32(truncatingIfNeeded: words[2])
        self.flags = Int32(truncatingIfNeeded: words[3])
        self.fd = Int32(truncatingIfNeeded: words[4])
        self.pos = off_t(truncatingIfNeeded: words[5])
    }
}

public struct lseek_arguments {
    public let fd: Int32
    public let offset: off_t
    public let whence: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.offset = off_t(truncatingIfNeeded: words[1])
        self.whence = Int32(truncatingIfNeeded: words[2])
    }
}

public struct truncate_arguments {
    public let path: UserInput  // const char *
    public let length: off_t
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.length = off_t(truncatingIfNeeded: words[1])
    }
}

public struct ftruncate_arguments {
    public let fd: Int32
    public let length: off_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.length = off_t(truncatingIfNeeded: words[1])
    }
}

public struct thr_kill2_arguments {
    public let pid: pid_t
    public let id: Int
    public let sig: Int32
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.id = Int(truncatingIfNeeded: words[1])
        self.sig = Int32(truncatingIfNeeded: words[2])
    }
}

public struct shm_unlink_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct cpuset_arguments {
    public let setid: UserOutput  // cpusetid_t *
    public init(_ words: borrowing SyscallWords) {
        self.setid = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct cpuset_setid_arguments {
    public let which: cpuwhich_t
    public let id: id_t
    public let setid: cpusetid_t
    public init(_ words: borrowing SyscallWords) {
        self.which = cpuwhich_t(truncatingIfNeeded: words[0])
        self.id = id_t(truncatingIfNeeded: words[1])
        self.setid = cpusetid_t(truncatingIfNeeded: words[2])
    }
}

public struct cpuset_getid_arguments {
    public let level: cpulevel_t
    public let which: cpuwhich_t
    public let id: id_t
    public let setid: UserOutput  // cpusetid_t *
    public init(_ words: borrowing SyscallWords) {
        self.level = cpulevel_t(truncatingIfNeeded: words[0])
        self.which = cpuwhich_t(truncatingIfNeeded: words[1])
        self.id = id_t(truncatingIfNeeded: words[2])
        self.setid = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct cpuset_getaffinity_arguments {
    public let level: cpulevel_t
    public let which: cpuwhich_t
    public let id: id_t
    public let cpusetsize: UInt
    public let mask: UserOutput  // cpuset_t *
    public init(_ words: borrowing SyscallWords) {
        self.level = cpulevel_t(truncatingIfNeeded: words[0])
        self.which = cpuwhich_t(truncatingIfNeeded: words[1])
        self.id = id_t(truncatingIfNeeded: words[2])
        self.cpusetsize = UInt(truncatingIfNeeded: words[3])
        self.mask = UserOutput(truncatingIfNeeded: words[4])
    }
}

public struct cpuset_setaffinity_arguments {
    public let level: cpulevel_t
    public let which: cpuwhich_t
    public let id: id_t
    public let cpusetsize: UInt
    public let mask: UserOutput  // const cpuset_t *
    public init(_ words: borrowing SyscallWords) {
        self.level = cpulevel_t(truncatingIfNeeded: words[0])
        self.which = cpuwhich_t(truncatingIfNeeded: words[1])
        self.id = id_t(truncatingIfNeeded: words[2])
        self.cpusetsize = UInt(truncatingIfNeeded: words[3])
        self.mask = UserOutput(truncatingIfNeeded: words[4])
    }
}

public struct faccessat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let amode: Int32
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.amode = Int32(truncatingIfNeeded: words[2])
        self.flag = Int32(truncatingIfNeeded: words[3])
    }
}

public struct fchmodat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let mode: mode_t
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
        self.flag = Int32(truncatingIfNeeded: words[3])
    }
}

public struct fchownat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let uid: uid_t
    public let gid: gid_t
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.uid = uid_t(truncatingIfNeeded: words[2])
        self.gid = gid_t(truncatingIfNeeded: words[3])
        self.flag = Int32(truncatingIfNeeded: words[4])
    }
}

public struct fexecve_arguments {
    public let fd: Int32
    public let argv: UserInput  // char **
    public let envv: UserInput  // char **
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.argv = UserInput(truncatingIfNeeded: words[1])
        self.envv = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct futimesat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let times: UserInput  // const struct timeval *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.times = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct linkat_arguments {
    public let fd1: Int32
    public let path1: UserInput  // const char *
    public let fd2: Int32
    public let path2: UserInput  // const char *
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd1 = Int32(truncatingIfNeeded: words[0])
        self.path1 = UserInput(truncatingIfNeeded: words[1])
        self.fd2 = Int32(truncatingIfNeeded: words[2])
        self.path2 = UserInput(truncatingIfNeeded: words[3])
        self.flag = Int32(truncatingIfNeeded: words[4])
    }
}

public struct mkdirat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
    }
}

public struct mkfifoat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
    }
}

public struct openat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let flag: Int32
    public let mode: mode_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.flag = Int32(truncatingIfNeeded: words[2])
        self.mode = mode_t(truncatingIfNeeded: words[3])
    }
}

public struct readlinkat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let buf: UserOutput  // char *
    public let bufsize: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.buf = UserOutput(truncatingIfNeeded: words[2])
        self.bufsize = UInt(truncatingIfNeeded: words[3])
    }
}

public struct renameat_arguments {
    public let oldfd: Int32
    public let old: UserInput  // const char *
    public let newfd: Int32
    public let new: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.oldfd = Int32(truncatingIfNeeded: words[0])
        self.old = UserInput(truncatingIfNeeded: words[1])
        self.newfd = Int32(truncatingIfNeeded: words[2])
        self.new = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct symlinkat_arguments {
    public let path1: UserInput  // const char *
    public let fd: Int32
    public let path2: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path1 = UserInput(truncatingIfNeeded: words[0])
        self.fd = Int32(truncatingIfNeeded: words[1])
        self.path2 = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct unlinkat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.flag = Int32(truncatingIfNeeded: words[2])
    }
}

public struct posix_openpt_arguments {
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.flags = Int32(truncatingIfNeeded: words[0])
    }
}

public struct jail_get_arguments {
    public let iovp: UserInput  // struct iovec *
    public let iovcnt: UInt32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.iovp = UserInput(truncatingIfNeeded: words[0])
        self.iovcnt = UInt32(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct jail_set_arguments {
    public let iovp: UserInput  // struct iovec *
    public let iovcnt: UInt32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.iovp = UserInput(truncatingIfNeeded: words[0])
        self.iovcnt = UInt32(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct jail_remove_arguments {
    public let jid: Int32
    public init(_ words: borrowing SyscallWords) {
        self.jid = Int32(truncatingIfNeeded: words[0])
    }
}

public struct __semctl_arguments {
    public let semid: Int32
    public let semnum: Int32
    public let cmd: Int32
    public let arg: UserInOut  // union semun *
    public init(_ words: borrowing SyscallWords) {
        self.semid = Int32(truncatingIfNeeded: words[0])
        self.semnum = Int32(truncatingIfNeeded: words[1])
        self.cmd = Int32(truncatingIfNeeded: words[2])
        self.arg = UserInOut(truncatingIfNeeded: words[3])
    }
}

public struct msgctl_arguments {
    public let msqid: Int32
    public let cmd: Int32
    public let buf: UserInOut  // struct msqid_ds *
    public init(_ words: borrowing SyscallWords) {
        self.msqid = Int32(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.buf = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct shmctl_arguments {
    public let shmid: Int32
    public let cmd: Int32
    public let buf: UserInOut  // struct shmid_ds *
    public init(_ words: borrowing SyscallWords) {
        self.shmid = Int32(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.buf = UserInOut(truncatingIfNeeded: words[2])
    }
}

public struct lpathconf_arguments {
    public let path: UserInput  // const char *
    public let name: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.name = Int32(truncatingIfNeeded: words[1])
    }
}

public struct __cap_rights_get_arguments {
    public let version: Int32
    public let fd: Int32
    public let rightsp: UserOutput  // cap_rights_t *
    public init(_ words: borrowing SyscallWords) {
        self.version = Int32(truncatingIfNeeded: words[0])
        self.fd = Int32(truncatingIfNeeded: words[1])
        self.rightsp = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct cap_getmode_arguments {
    public let modep: UserOutput  // u_int *
    public init(_ words: borrowing SyscallWords) {
        self.modep = UserOutput(truncatingIfNeeded: words[0])
    }
}

public struct pdfork_arguments {
    public let fdp: UserOutput  // int *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fdp = UserOutput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct pdkill_arguments {
    public let fd: Int32
    public let signum: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.signum = Int32(truncatingIfNeeded: words[1])
    }
}

public struct pdgetpid_arguments {
    public let fd: Int32
    public let pidp: UserOutput  // pid_t *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.pidp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct pselect_arguments {
    public let nd: Int32
    public let `in`: UserInOut  // fd_set *
    public let ou: UserInOut  // fd_set *
    public let ex: UserInOut  // fd_set *
    public let ts: UserInput  // const struct timespec *
    public let sm: UserInput  // const sigset_t *
    public init(_ words: borrowing SyscallWords) {
        self.nd = Int32(truncatingIfNeeded: words[0])
        self.in = UserInOut(truncatingIfNeeded: words[1])
        self.ou = UserInOut(truncatingIfNeeded: words[2])
        self.ex = UserInOut(truncatingIfNeeded: words[3])
        self.ts = UserInput(truncatingIfNeeded: words[4])
        self.sm = UserInput(truncatingIfNeeded: words[5])
    }
}

public struct getloginclass_arguments {
    public let namebuf: UserOutput  // char *
    public let namelen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.namebuf = UserOutput(truncatingIfNeeded: words[0])
        self.namelen = UInt(truncatingIfNeeded: words[1])
    }
}

public struct setloginclass_arguments {
    public let namebuf: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.namebuf = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct rctl_get_racct_arguments {
    public let inbufp: UserInput  // const void *
    public let inbuflen: UInt
    public let outbufp: UserOutput  // void *
    public let outbuflen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.inbufp = UserInput(truncatingIfNeeded: words[0])
        self.inbuflen = UInt(truncatingIfNeeded: words[1])
        self.outbufp = UserOutput(truncatingIfNeeded: words[2])
        self.outbuflen = UInt(truncatingIfNeeded: words[3])
    }
}

public struct rctl_get_rules_arguments {
    public let inbufp: UserInput  // const void *
    public let inbuflen: UInt
    public let outbufp: UserOutput  // void *
    public let outbuflen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.inbufp = UserInput(truncatingIfNeeded: words[0])
        self.inbuflen = UInt(truncatingIfNeeded: words[1])
        self.outbufp = UserOutput(truncatingIfNeeded: words[2])
        self.outbuflen = UInt(truncatingIfNeeded: words[3])
    }
}

public struct rctl_get_limits_arguments {
    public let inbufp: UserInput  // const void *
    public let inbuflen: UInt
    public let outbufp: UserOutput  // void *
    public let outbuflen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.inbufp = UserInput(truncatingIfNeeded: words[0])
        self.inbuflen = UInt(truncatingIfNeeded: words[1])
        self.outbufp = UserOutput(truncatingIfNeeded: words[2])
        self.outbuflen = UInt(truncatingIfNeeded: words[3])
    }
}

public struct rctl_add_rule_arguments {
    public let inbufp: UserInput  // const void *
    public let inbuflen: UInt
    public let outbufp: UserOutput  // void *
    public let outbuflen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.inbufp = UserInput(truncatingIfNeeded: words[0])
        self.inbuflen = UInt(truncatingIfNeeded: words[1])
        self.outbufp = UserOutput(truncatingIfNeeded: words[2])
        self.outbuflen = UInt(truncatingIfNeeded: words[3])
    }
}

public struct rctl_remove_rule_arguments {
    public let inbufp: UserInput  // const void *
    public let inbuflen: UInt
    public let outbufp: UserOutput  // void *
    public let outbuflen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.inbufp = UserInput(truncatingIfNeeded: words[0])
        self.inbuflen = UInt(truncatingIfNeeded: words[1])
        self.outbufp = UserOutput(truncatingIfNeeded: words[2])
        self.outbuflen = UInt(truncatingIfNeeded: words[3])
    }
}

public struct posix_fallocate_arguments {
    public let fd: Int32
    public let offset: off_t
    public let len: off_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.offset = off_t(truncatingIfNeeded: words[1])
        self.len = off_t(truncatingIfNeeded: words[2])
    }
}

public struct posix_fadvise_arguments {
    public let fd: Int32
    public let offset: off_t
    public let len: off_t
    public let advice: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.offset = off_t(truncatingIfNeeded: words[1])
        self.len = off_t(truncatingIfNeeded: words[2])
        self.advice = Int32(truncatingIfNeeded: words[3])
    }
}

public struct wait6_arguments {
    public let idtype: UInt32
    public let id: id_t
    public let status: UserOutput  // int *
    public let options: Int32
    public let wrusage: UserOutput  // struct __wrusage *
    public let info: UserOutput  // struct __siginfo *
    public init(_ words: borrowing SyscallWords) {
        self.idtype = UInt32(truncatingIfNeeded: words[0])
        self.id = id_t(truncatingIfNeeded: words[1])
        self.status = UserOutput(truncatingIfNeeded: words[2])
        self.options = Int32(truncatingIfNeeded: words[3])
        self.wrusage = UserOutput(truncatingIfNeeded: words[4])
        self.info = UserOutput(truncatingIfNeeded: words[5])
    }
}

public struct cap_rights_limit_arguments {
    public let fd: Int32
    public let rightsp: UserInput  // cap_rights_t *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.rightsp = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct cap_ioctls_limit_arguments {
    public let fd: Int32
    public let cmds: UserInput  // const u_long *
    public let ncmds: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.cmds = UserInput(truncatingIfNeeded: words[1])
        self.ncmds = UInt(truncatingIfNeeded: words[2])
    }
}

public struct cap_ioctls_get_arguments {
    public let fd: Int32
    public let cmds: UserOutput  // u_long *
    public let maxcmds: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.cmds = UserOutput(truncatingIfNeeded: words[1])
        self.maxcmds = UInt(truncatingIfNeeded: words[2])
    }
}

public struct cap_fcntls_limit_arguments {
    public let fd: Int32
    public let fcntlrights: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.fcntlrights = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct cap_fcntls_get_arguments {
    public let fd: Int32
    public let fcntlrightsp: UserOutput  // uint32_t *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.fcntlrightsp = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct bindat_arguments {
    public let fd: Int32
    public let s: Int32
    public let name: UserInput  // const struct sockaddr *
    public let namelen: __socklen_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.s = Int32(truncatingIfNeeded: words[1])
        self.name = UserInput(truncatingIfNeeded: words[2])
        self.namelen = __socklen_t(truncatingIfNeeded: words[3])
    }
}

public struct connectat_arguments {
    public let fd: Int32
    public let s: Int32
    public let name: UserInput  // const struct sockaddr *
    public let namelen: __socklen_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.s = Int32(truncatingIfNeeded: words[1])
        self.name = UserInput(truncatingIfNeeded: words[2])
        self.namelen = __socklen_t(truncatingIfNeeded: words[3])
    }
}

public struct chflagsat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let flags: UInt
    public let atflag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.flags = UInt(truncatingIfNeeded: words[2])
        self.atflag = Int32(truncatingIfNeeded: words[3])
    }
}

public struct accept4_arguments {
    public let s: Int32
    public let name: UserOutput  // struct sockaddr *
    public let anamelen: UserInOut  // __socklen_t *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.s = Int32(truncatingIfNeeded: words[0])
        self.name = UserOutput(truncatingIfNeeded: words[1])
        self.anamelen = UserInOut(truncatingIfNeeded: words[2])
        self.flags = Int32(truncatingIfNeeded: words[3])
    }
}

public struct pipe2_arguments {
    public let fildes: UserOutput  // int *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fildes = UserOutput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct aio_mlock_arguments {
    public let aiocbp: UserInput  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct procctl_arguments {
    public let idtype: UInt32
    public let id: id_t
    public let com: Int32
    public let data: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.idtype = UInt32(truncatingIfNeeded: words[0])
        self.id = id_t(truncatingIfNeeded: words[1])
        self.com = Int32(truncatingIfNeeded: words[2])
        self.data = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct ppoll_arguments {
    public let fds: UserInOut  // struct pollfd *
    public let nfds: UInt32
    public let ts: UserInput  // const struct timespec *
    public let set: UserInput  // const sigset_t *
    public init(_ words: borrowing SyscallWords) {
        self.fds = UserInOut(truncatingIfNeeded: words[0])
        self.nfds = UInt32(truncatingIfNeeded: words[1])
        self.ts = UserInput(truncatingIfNeeded: words[2])
        self.set = UserInput(truncatingIfNeeded: words[3])
    }
}

public struct futimens_arguments {
    public let fd: Int32
    public let times: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.times = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct utimensat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let times: UserInput  // const struct timespec *
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.times = UserInput(truncatingIfNeeded: words[2])
        self.flag = Int32(truncatingIfNeeded: words[3])
    }
}

public struct fdatasync_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct fstat_arguments {
    public let fd: Int32
    public let sb: UserOutput  // struct stat *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.sb = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct fstatat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let buf: UserOutput  // struct stat *
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.buf = UserOutput(truncatingIfNeeded: words[2])
        self.flag = Int32(truncatingIfNeeded: words[3])
    }
}

public struct fhstat_arguments {
    public let u_fhp: UserInput  // const struct fhandle *
    public let sb: UserOutput  // struct stat *
    public init(_ words: borrowing SyscallWords) {
        self.u_fhp = UserInput(truncatingIfNeeded: words[0])
        self.sb = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct getdirentries_arguments {
    public let fd: Int32
    public let buf: UserOutput  // char *
    public let count: UInt
    public let basep: UserOutput  // off_t *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
        self.count = UInt(truncatingIfNeeded: words[2])
        self.basep = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct statfs_arguments {
    public let path: UserInput  // const char *
    public let buf: UserOutput  // struct statfs *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct fstatfs_arguments {
    public let fd: Int32
    public let buf: UserOutput  // struct statfs *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct getfsstat_arguments {
    public let buf: UserOutput  // struct statfs *
    public let bufsize: Int
    public let mode: Int32
    public init(_ words: borrowing SyscallWords) {
        self.buf = UserOutput(truncatingIfNeeded: words[0])
        self.bufsize = Int(truncatingIfNeeded: words[1])
        self.mode = Int32(truncatingIfNeeded: words[2])
    }
}

public struct fhstatfs_arguments {
    public let u_fhp: UserInput  // const struct fhandle *
    public let buf: UserOutput  // struct statfs *
    public init(_ words: borrowing SyscallWords) {
        self.u_fhp = UserInput(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct mknodat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let mode: mode_t
    public let dev: dev_t
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
        self.dev = dev_t(truncatingIfNeeded: words[3])
    }
}

public struct kevent_arguments {
    public let fd: Int32
    public let changelist: UserInput  // const struct kevent *
    public let nchanges: Int32
    public let eventlist: UserOutput  // struct kevent *
    public let nevents: Int32
    public let timeout: UserInput  // const struct timespec *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.changelist = UserInput(truncatingIfNeeded: words[1])
        self.nchanges = Int32(truncatingIfNeeded: words[2])
        self.eventlist = UserOutput(truncatingIfNeeded: words[3])
        self.nevents = Int32(truncatingIfNeeded: words[4])
        self.timeout = UserInput(truncatingIfNeeded: words[5])
    }
}

public struct cpuset_getdomain_arguments {
    public let level: cpulevel_t
    public let which: cpuwhich_t
    public let id: id_t
    public let domainsetsize: UInt
    public let mask: UserOutput  // domainset_t *
    public let policy: UserOutput  // int *
    public init(_ words: borrowing SyscallWords) {
        self.level = cpulevel_t(truncatingIfNeeded: words[0])
        self.which = cpuwhich_t(truncatingIfNeeded: words[1])
        self.id = id_t(truncatingIfNeeded: words[2])
        self.domainsetsize = UInt(truncatingIfNeeded: words[3])
        self.mask = UserOutput(truncatingIfNeeded: words[4])
        self.policy = UserOutput(truncatingIfNeeded: words[5])
    }
}

public struct cpuset_setdomain_arguments {
    public let level: cpulevel_t
    public let which: cpuwhich_t
    public let id: id_t
    public let domainsetsize: UInt
    public let mask: UserInput  // domainset_t *
    public let policy: Int32
    public init(_ words: borrowing SyscallWords) {
        self.level = cpulevel_t(truncatingIfNeeded: words[0])
        self.which = cpuwhich_t(truncatingIfNeeded: words[1])
        self.id = id_t(truncatingIfNeeded: words[2])
        self.domainsetsize = UInt(truncatingIfNeeded: words[3])
        self.mask = UserInput(truncatingIfNeeded: words[4])
        self.policy = Int32(truncatingIfNeeded: words[5])
    }
}

public struct getrandom_arguments {
    public let buf: UserOutput  // void *
    public let buflen: UInt
    public let flags: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.buf = UserOutput(truncatingIfNeeded: words[0])
        self.buflen = UInt(truncatingIfNeeded: words[1])
        self.flags = UInt32(truncatingIfNeeded: words[2])
    }
}

public struct getfhat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let fhp: UserOutput  // struct fhandle *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.fhp = UserOutput(truncatingIfNeeded: words[2])
        self.flags = Int32(truncatingIfNeeded: words[3])
    }
}

public struct fhlink_arguments {
    public let fhp: UserInput  // struct fhandle *
    public let to: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.fhp = UserInput(truncatingIfNeeded: words[0])
        self.to = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct fhlinkat_arguments {
    public let fhp: UserInput  // struct fhandle *
    public let tofd: Int32
    public let to: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.fhp = UserInput(truncatingIfNeeded: words[0])
        self.tofd = Int32(truncatingIfNeeded: words[1])
        self.to = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct fhreadlink_arguments {
    public let fhp: UserInput  // struct fhandle *
    public let buf: UserOutput  // char *
    public let bufsize: UInt
    public init(_ words: borrowing SyscallWords) {
        self.fhp = UserInput(truncatingIfNeeded: words[0])
        self.buf = UserOutput(truncatingIfNeeded: words[1])
        self.bufsize = UInt(truncatingIfNeeded: words[2])
    }
}

public struct funlinkat_arguments {
    public let dfd: Int32
    public let path: UserInput  // const char *
    public let fd: Int32
    public let flag: Int32
    public init(_ words: borrowing SyscallWords) {
        self.dfd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.fd = Int32(truncatingIfNeeded: words[2])
        self.flag = Int32(truncatingIfNeeded: words[3])
    }
}

public struct copy_file_range_arguments {
    public let infd: Int32
    public let inoffp: UserInOut  // off_t *
    public let outfd: Int32
    public let outoffp: UserInOut  // off_t *
    public let len: UInt
    public let flags: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.infd = Int32(truncatingIfNeeded: words[0])
        self.inoffp = UserInOut(truncatingIfNeeded: words[1])
        self.outfd = Int32(truncatingIfNeeded: words[2])
        self.outoffp = UserInOut(truncatingIfNeeded: words[3])
        self.len = UInt(truncatingIfNeeded: words[4])
        self.flags = UInt32(truncatingIfNeeded: words[5])
    }
}

public struct __sysctlbyname_arguments {
    public let name: UserInput  // const char *
    public let namelen: UInt
    public let old: UserOutput  // void *
    public let oldlenp: UserInOut  // size_t *
    public let new: UserInput  // void *
    public let newlen: UInt
    public init(_ words: borrowing SyscallWords) {
        self.name = UserInput(truncatingIfNeeded: words[0])
        self.namelen = UInt(truncatingIfNeeded: words[1])
        self.old = UserOutput(truncatingIfNeeded: words[2])
        self.oldlenp = UserInOut(truncatingIfNeeded: words[3])
        self.new = UserInput(truncatingIfNeeded: words[4])
        self.newlen = UInt(truncatingIfNeeded: words[5])
    }
}

public struct shm_open2_arguments {
    public let path: UserInput  // const char *
    public let flags: Int32
    public let mode: mode_t
    public let shmflags: Int32
    public let name: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.mode = mode_t(truncatingIfNeeded: words[2])
        self.shmflags = Int32(truncatingIfNeeded: words[3])
        self.name = UserInput(truncatingIfNeeded: words[4])
    }
}

public struct shm_rename_arguments {
    public let path_from: UserInput  // const char *
    public let path_to: UserInput  // const char *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.path_from = UserInput(truncatingIfNeeded: words[0])
        self.path_to = UserInput(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct sigfastblock_arguments {
    public let cmd: Int32
    public let ptr: UserInOut  // void *
    public init(_ words: borrowing SyscallWords) {
        self.cmd = Int32(truncatingIfNeeded: words[0])
        self.ptr = UserInOut(truncatingIfNeeded: words[1])
    }
}

public struct __realpathat_arguments {
    public let fd: Int32
    public let path: UserInput  // const char *
    public let buf: UserOutput  // char *
    public let size: UInt
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.path = UserInput(truncatingIfNeeded: words[1])
        self.buf = UserOutput(truncatingIfNeeded: words[2])
        self.size = UInt(truncatingIfNeeded: words[3])
        self.flags = Int32(truncatingIfNeeded: words[4])
    }
}

public struct close_range_arguments {
    public let lowfd: UInt32
    public let highfd: UInt32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.lowfd = UInt32(truncatingIfNeeded: words[0])
        self.highfd = UInt32(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct rpctls_syscall_arguments {
    public let socookie: UInt64
    public init(_ words: borrowing SyscallWords) {
        self.socookie = UInt64(truncatingIfNeeded: words[0])
    }
}

public struct __specialfd_arguments {
    public let type: Int32
    public let req: UserInput  // const void *
    public let len: UInt
    public init(_ words: borrowing SyscallWords) {
        self.type = Int32(truncatingIfNeeded: words[0])
        self.req = UserInput(truncatingIfNeeded: words[1])
        self.len = UInt(truncatingIfNeeded: words[2])
    }
}

public struct aio_writev_arguments {
    public let aiocbp: UserInOut  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInOut(truncatingIfNeeded: words[0])
    }
}

public struct aio_readv_arguments {
    public let aiocbp: UserInOut  // struct aiocb *
    public init(_ words: borrowing SyscallWords) {
        self.aiocbp = UserInOut(truncatingIfNeeded: words[0])
    }
}

public struct fspacectl_arguments {
    public let fd: Int32
    public let cmd: Int32
    public let rqsr: UserInput  // const struct spacectl_range *
    public let flags: Int32
    public let rmsr: UserOutput  // struct spacectl_range *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.cmd = Int32(truncatingIfNeeded: words[1])
        self.rqsr = UserInput(truncatingIfNeeded: words[2])
        self.flags = Int32(truncatingIfNeeded: words[3])
        self.rmsr = UserOutput(truncatingIfNeeded: words[4])
    }
}

public struct swapoff_arguments {
    public let name: UserInput  // const char *
    public let flags: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.name = UserInput(truncatingIfNeeded: words[0])
        self.flags = UInt32(truncatingIfNeeded: words[1])
    }
}

public struct kqueuex_arguments {
    public let flags: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.flags = UInt32(truncatingIfNeeded: words[0])
    }
}

public struct membarrier_arguments {
    public let cmd: Int32
    public let flags: UInt32
    public let cpu_id: Int32
    public init(_ words: borrowing SyscallWords) {
        self.cmd = Int32(truncatingIfNeeded: words[0])
        self.flags = UInt32(truncatingIfNeeded: words[1])
        self.cpu_id = Int32(truncatingIfNeeded: words[2])
    }
}

public struct timerfd_create_arguments {
    public let clockid: Int32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.clockid = Int32(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct timerfd_gettime_arguments {
    public let fd: Int32
    public let curr_value: UserOutput  // struct itimerspec *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.curr_value = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct timerfd_settime_arguments {
    public let fd: Int32
    public let flags: Int32
    public let new_value: UserInput  // const struct itimerspec *
    public let old_value: UserOutput  // struct itimerspec *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.new_value = UserInput(truncatingIfNeeded: words[2])
        self.old_value = UserOutput(truncatingIfNeeded: words[3])
    }
}

public struct kcmp_arguments {
    public let pid1: pid_t
    public let pid2: pid_t
    public let type: Int32
    public let idx1: UInt
    public let idx2: UInt
    public init(_ words: borrowing SyscallWords) {
        self.pid1 = pid_t(truncatingIfNeeded: words[0])
        self.pid2 = pid_t(truncatingIfNeeded: words[1])
        self.type = Int32(truncatingIfNeeded: words[2])
        self.idx1 = UInt(truncatingIfNeeded: words[3])
        self.idx2 = UInt(truncatingIfNeeded: words[4])
    }
}

public struct getrlimitusage_arguments {
    public let which: UInt32
    public let flags: Int32
    public let res: UserOutput  // rlim_t *
    public init(_ words: borrowing SyscallWords) {
        self.which = UInt32(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
        self.res = UserOutput(truncatingIfNeeded: words[2])
    }
}

public struct fchroot_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct setcred_arguments {
    public let flags: UInt32
    public let wcred: UserInput  // const struct setcred *
    public let size: UInt
    public init(_ words: borrowing SyscallWords) {
        self.flags = UInt32(truncatingIfNeeded: words[0])
        self.wcred = UserInput(truncatingIfNeeded: words[1])
        self.size = UInt(truncatingIfNeeded: words[2])
    }
}

public struct exterrctl_arguments {
    public let op: UInt32
    public let flags: UInt32
    public let ptr: UserInput  // void *
    public init(_ words: borrowing SyscallWords) {
        self.op = UInt32(truncatingIfNeeded: words[0])
        self.flags = UInt32(truncatingIfNeeded: words[1])
        self.ptr = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct inotify_add_watch_at_arguments {
    public let fd: Int32
    public let dfd: Int32
    public let path: UserInput  // const char *
    public let mask: UInt32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.dfd = Int32(truncatingIfNeeded: words[1])
        self.path = UserInput(truncatingIfNeeded: words[2])
        self.mask = UInt32(truncatingIfNeeded: words[3])
    }
}

public struct inotify_rm_watch_arguments {
    public let fd: Int32
    public let wd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.wd = Int32(truncatingIfNeeded: words[1])
    }
}

public struct getgroups_arguments {
    public let gidsetsize: Int32
    public let gidset: UserOutput  // gid_t *
    public init(_ words: borrowing SyscallWords) {
        self.gidsetsize = Int32(truncatingIfNeeded: words[0])
        self.gidset = UserOutput(truncatingIfNeeded: words[1])
    }
}

public struct setgroups_arguments {
    public let gidsetsize: Int32
    public let gidset: UserInput  // const gid_t *
    public init(_ words: borrowing SyscallWords) {
        self.gidsetsize = Int32(truncatingIfNeeded: words[0])
        self.gidset = UserInput(truncatingIfNeeded: words[1])
    }
}

public struct jail_attach_jd_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct jail_remove_jd_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}

public struct kexec_load_arguments {
    public let entry: UInt64
    public let nseg: UInt
    public let segments: UserInput  // struct kexec_segment *
    public let flags: UInt
    public init(_ words: borrowing SyscallWords) {
        self.entry = UInt64(truncatingIfNeeded: words[0])
        self.nseg = UInt(truncatingIfNeeded: words[1])
        self.segments = UserInput(truncatingIfNeeded: words[2])
        self.flags = UInt(truncatingIfNeeded: words[3])
    }
}

public struct pdrfork_arguments {
    public let fdp: UserOutput  // int *
    public let pdflags: Int32
    public let rfflags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fdp = UserOutput(truncatingIfNeeded: words[0])
        self.pdflags = Int32(truncatingIfNeeded: words[1])
        self.rfflags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct pdwait_arguments {
    public let fd: Int32
    public let status: UserOutput  // int *
    public let options: Int32
    public let wrusage: UserOutput  // struct __wrusage *
    public let info: UserOutput  // struct __siginfo *
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
        self.status = UserOutput(truncatingIfNeeded: words[1])
        self.options = Int32(truncatingIfNeeded: words[2])
        self.wrusage = UserOutput(truncatingIfNeeded: words[3])
        self.info = UserOutput(truncatingIfNeeded: words[4])
    }
}

public struct renameat2_arguments {
    public let oldfd: Int32
    public let old: UserInput  // const char *
    public let newfd: Int32
    public let new: UserInput  // const char *
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.oldfd = Int32(truncatingIfNeeded: words[0])
        self.old = UserInput(truncatingIfNeeded: words[1])
        self.newfd = Int32(truncatingIfNeeded: words[2])
        self.new = UserInput(truncatingIfNeeded: words[3])
        self.flags = Int32(truncatingIfNeeded: words[4])
    }
}

public struct pdopenpid_arguments {
    public let pid: pid_t
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.pid = pid_t(truncatingIfNeeded: words[0])
        self.flags = Int32(truncatingIfNeeded: words[1])
    }
}

public struct pddupfd_arguments {
    public let pd: Int32
    public let fd: Int32
    public let flags: Int32
    public init(_ words: borrowing SyscallWords) {
        self.pd = Int32(truncatingIfNeeded: words[0])
        self.fd = Int32(truncatingIfNeeded: words[1])
        self.flags = Int32(truncatingIfNeeded: words[2])
    }
}

public struct pdptrace_arguments {
    public let req: Int32
    public let pfd: Int32
    public let lwpid: Int32
    public let addr: UserInOut  // void *
    public let data: Int32
    public init(_ words: borrowing SyscallWords) {
        self.req = Int32(truncatingIfNeeded: words[0])
        self.pfd = Int32(truncatingIfNeeded: words[1])
        self.lwpid = Int32(truncatingIfNeeded: words[2])
        self.addr = UserInOut(truncatingIfNeeded: words[3])
        self.data = Int32(truncatingIfNeeded: words[4])
    }
}

public struct chaltroot_arguments {
    public let path: UserInput  // const char *
    public init(_ words: borrowing SyscallWords) {
        self.path = UserInput(truncatingIfNeeded: words[0])
    }
}

public struct fchaltroot_arguments {
    public let fd: Int32
    public init(_ words: borrowing SyscallWords) {
        self.fd = Int32(truncatingIfNeeded: words[0])
    }
}
