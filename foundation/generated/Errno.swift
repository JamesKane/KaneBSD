// SPDX-License-Identifier: BSD-2-Clause
// Written by `./kb abi` from FreeBSD's sources. Do not edit.
//
// FreeBSD's error numbers, from sys/errno.h.

/// Why something failed, as a program sees it. There is no zero: success is not an error.
/// The negative numbers of FreeBSD's kernel are not errors, and are not here.
public enum Errno: Int32, Error {
    case EPERM = 1
    case ENOENT = 2
    case ESRCH = 3
    case EINTR = 4
    case EIO = 5
    case ENXIO = 6
    case E2BIG = 7
    case ENOEXEC = 8
    case EBADF = 9
    case ECHILD = 10
    case EDEADLK = 11
    case ENOMEM = 12
    case EACCES = 13
    case EFAULT = 14
    case ENOTBLK = 15
    case EBUSY = 16
    case EEXIST = 17
    case EXDEV = 18
    case ENODEV = 19
    case ENOTDIR = 20
    case EISDIR = 21
    case EINVAL = 22
    case ENFILE = 23
    case EMFILE = 24
    case ENOTTY = 25
    case ETXTBSY = 26
    case EFBIG = 27
    case ENOSPC = 28
    case ESPIPE = 29
    case EROFS = 30
    case EMLINK = 31
    case EPIPE = 32
    case EDOM = 33
    case ERANGE = 34
    case EAGAIN = 35
    case EINPROGRESS = 36
    case EALREADY = 37
    case ENOTSOCK = 38
    case EDESTADDRREQ = 39
    case EMSGSIZE = 40
    case EPROTOTYPE = 41
    case ENOPROTOOPT = 42
    case EPROTONOSUPPORT = 43
    case ESOCKTNOSUPPORT = 44
    case EOPNOTSUPP = 45
    case EPFNOSUPPORT = 46
    case EAFNOSUPPORT = 47
    case EADDRINUSE = 48
    case EADDRNOTAVAIL = 49
    case ENETDOWN = 50
    case ENETUNREACH = 51
    case ENETRESET = 52
    case ECONNABORTED = 53
    case ECONNRESET = 54
    case ENOBUFS = 55
    case EISCONN = 56
    case ENOTCONN = 57
    case ESHUTDOWN = 58
    case ETOOMANYREFS = 59
    case ETIMEDOUT = 60
    case ECONNREFUSED = 61
    case ELOOP = 62
    case ENAMETOOLONG = 63
    case EHOSTDOWN = 64
    case EHOSTUNREACH = 65
    case ENOTEMPTY = 66
    case EPROCLIM = 67
    case EUSERS = 68
    case EDQUOT = 69
    case ESTALE = 70
    case EREMOTE = 71
    case EBADRPC = 72
    case ERPCMISMATCH = 73
    case EPROGUNAVAIL = 74
    case EPROGMISMATCH = 75
    case EPROCUNAVAIL = 76
    case ENOLCK = 77
    case ENOSYS = 78
    case EFTYPE = 79
    case EAUTH = 80
    case ENEEDAUTH = 81
    case EIDRM = 82
    case ENOMSG = 83
    case EOVERFLOW = 84
    case ECANCELED = 85
    case EILSEQ = 86
    case ENOATTR = 87
    case EDOOFUS = 88
    case EBADMSG = 89
    case EMULTIHOP = 90
    case ENOLINK = 91
    case EPROTO = 92
    case ENOTCAPABLE = 93
    case ECAPMODE = 94
    case ENOTRECOVERABLE = 95
    case EOWNERDEAD = 96
    case EINTEGRITY = 97

    public static var EWOULDBLOCK: Errno { .EAGAIN }
    public static var ENOTSUP: Errno { .EOPNOTSUPP }

    public var name: StaticString {
        switch self {
        case .EPERM: "EPERM"
        case .ENOENT: "ENOENT"
        case .ESRCH: "ESRCH"
        case .EINTR: "EINTR"
        case .EIO: "EIO"
        case .ENXIO: "ENXIO"
        case .E2BIG: "E2BIG"
        case .ENOEXEC: "ENOEXEC"
        case .EBADF: "EBADF"
        case .ECHILD: "ECHILD"
        case .EDEADLK: "EDEADLK"
        case .ENOMEM: "ENOMEM"
        case .EACCES: "EACCES"
        case .EFAULT: "EFAULT"
        case .ENOTBLK: "ENOTBLK"
        case .EBUSY: "EBUSY"
        case .EEXIST: "EEXIST"
        case .EXDEV: "EXDEV"
        case .ENODEV: "ENODEV"
        case .ENOTDIR: "ENOTDIR"
        case .EISDIR: "EISDIR"
        case .EINVAL: "EINVAL"
        case .ENFILE: "ENFILE"
        case .EMFILE: "EMFILE"
        case .ENOTTY: "ENOTTY"
        case .ETXTBSY: "ETXTBSY"
        case .EFBIG: "EFBIG"
        case .ENOSPC: "ENOSPC"
        case .ESPIPE: "ESPIPE"
        case .EROFS: "EROFS"
        case .EMLINK: "EMLINK"
        case .EPIPE: "EPIPE"
        case .EDOM: "EDOM"
        case .ERANGE: "ERANGE"
        case .EAGAIN: "EAGAIN"
        case .EINPROGRESS: "EINPROGRESS"
        case .EALREADY: "EALREADY"
        case .ENOTSOCK: "ENOTSOCK"
        case .EDESTADDRREQ: "EDESTADDRREQ"
        case .EMSGSIZE: "EMSGSIZE"
        case .EPROTOTYPE: "EPROTOTYPE"
        case .ENOPROTOOPT: "ENOPROTOOPT"
        case .EPROTONOSUPPORT: "EPROTONOSUPPORT"
        case .ESOCKTNOSUPPORT: "ESOCKTNOSUPPORT"
        case .EOPNOTSUPP: "EOPNOTSUPP"
        case .EPFNOSUPPORT: "EPFNOSUPPORT"
        case .EAFNOSUPPORT: "EAFNOSUPPORT"
        case .EADDRINUSE: "EADDRINUSE"
        case .EADDRNOTAVAIL: "EADDRNOTAVAIL"
        case .ENETDOWN: "ENETDOWN"
        case .ENETUNREACH: "ENETUNREACH"
        case .ENETRESET: "ENETRESET"
        case .ECONNABORTED: "ECONNABORTED"
        case .ECONNRESET: "ECONNRESET"
        case .ENOBUFS: "ENOBUFS"
        case .EISCONN: "EISCONN"
        case .ENOTCONN: "ENOTCONN"
        case .ESHUTDOWN: "ESHUTDOWN"
        case .ETOOMANYREFS: "ETOOMANYREFS"
        case .ETIMEDOUT: "ETIMEDOUT"
        case .ECONNREFUSED: "ECONNREFUSED"
        case .ELOOP: "ELOOP"
        case .ENAMETOOLONG: "ENAMETOOLONG"
        case .EHOSTDOWN: "EHOSTDOWN"
        case .EHOSTUNREACH: "EHOSTUNREACH"
        case .ENOTEMPTY: "ENOTEMPTY"
        case .EPROCLIM: "EPROCLIM"
        case .EUSERS: "EUSERS"
        case .EDQUOT: "EDQUOT"
        case .ESTALE: "ESTALE"
        case .EREMOTE: "EREMOTE"
        case .EBADRPC: "EBADRPC"
        case .ERPCMISMATCH: "ERPCMISMATCH"
        case .EPROGUNAVAIL: "EPROGUNAVAIL"
        case .EPROGMISMATCH: "EPROGMISMATCH"
        case .EPROCUNAVAIL: "EPROCUNAVAIL"
        case .ENOLCK: "ENOLCK"
        case .ENOSYS: "ENOSYS"
        case .EFTYPE: "EFTYPE"
        case .EAUTH: "EAUTH"
        case .ENEEDAUTH: "ENEEDAUTH"
        case .EIDRM: "EIDRM"
        case .ENOMSG: "ENOMSG"
        case .EOVERFLOW: "EOVERFLOW"
        case .ECANCELED: "ECANCELED"
        case .EILSEQ: "EILSEQ"
        case .ENOATTR: "ENOATTR"
        case .EDOOFUS: "EDOOFUS"
        case .EBADMSG: "EBADMSG"
        case .EMULTIHOP: "EMULTIHOP"
        case .ENOLINK: "ENOLINK"
        case .EPROTO: "EPROTO"
        case .ENOTCAPABLE: "ENOTCAPABLE"
        case .ECAPMODE: "ECAPMODE"
        case .ENOTRECOVERABLE: "ENOTRECOVERABLE"
        case .EOWNERDEAD: "EOWNERDEAD"
        case .EINTEGRITY: "EINTEGRITY"
        }
    }
}
