// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What may be done through a descriptor: stock's `cap_rights_t`. It is the same two words, so
/// that L6 can copy them to and from a program. Each word says in a bit of its own which of the
/// two it is, and its top two bits are the version, which is 0.
public struct CapabilityRights: Equatable, BitwiseCopyable, Sendable {
    public private(set) var first: UInt64
    public private(set) var second: UInt64

    private static var firstMark: UInt64 { 1 << 57 }
    private static var secondMark: UInt64 { 1 << 58 }
    /// The bits of a word that are rights. Those above say which word it is.
    private static var rightBits: UInt64 { firstMark - 1 }

    private init(words first: UInt64, _ second: UInt64) {
        self.first = first
        self.second = second
    }

    /// Words that a program passed. Nil, stock's `EINVAL`, when `cap_rights_is_valid` would
    /// refuse them: another version, a wrong mark, or a bit that names no right.
    public init?(first: UInt64, second: UInt64) {
        let all = Self.all
        guard first & all.first == first, second & all.second == second,
              first & Self.firstMark != 0, second & Self.secondMark != 0 else { return nil }
        self.init(words: first, second)
    }

    public static var none: CapabilityRights { CapabilityRights(words: firstMark, secondMark) }
    /// Every right that stock has, those without a name too: that of a new descriptor.
    public static var all: CapabilityRights {
        CapabilityRights(words: firstMark | 0x0000_0fff_ffff_ffff, secondMark | 0x0000_0000_01ff_ffff)
    }

    public var isEmpty: Bool { self == .none }

    /// Whether all of `needed` are here.
    public func contains(_ needed: CapabilityRights) -> Bool {
        first & needed.first == needed.first && second & needed.second == needed.second
    }

    public mutating func merge(_ other: CapabilityRights) {
        first |= other.first
        second |= other.second
    }

    public mutating func remove(_ other: CapabilityRights) {
        first &= ~(other.first & Self.rightBits)
        second &= ~(other.second & Self.rightBits)
    }

    public mutating func intersect(_ other: CapabilityRights) {
        first &= other.first | ~Self.rightBits
        second &= other.second | ~Self.rightBits
    }

    public static func | (left: CapabilityRights, right: CapabilityRights) -> CapabilityRights {
        var result = left
        result.merge(right)
        return result
    }

    /// The check of a look-up: `ENOTCAPABLE` unless all of `needed` are here.
    public func require(_ needed: CapabilityRights) throws(Errno) {
        if !contains(needed) { throw .ENOTCAPABLE }
    }

    /// `cap_rights_limit`: rights are only ever given up. `ENOTCAPABLE` for one that is not
    /// here, and then nothing changes.
    public mutating func limit(to new: CapabilityRights) throws(Errno) {
        try require(new)
        self = new
    }

    private static func right(_ word: Int, _ bit: UInt64) -> CapabilityRights {
        word == 0 ? CapabilityRights(words: firstMark | bit, secondMark)
            : CapabilityRights(words: firstMark, secondMark | bit)
    }
}

/// Stock's names (sys/capsicum.h).
extension CapabilityRights {
    public static var CAP_READ: CapabilityRights { right(0, 0x0000000000000001) }
    public static var CAP_WRITE: CapabilityRights { right(0, 0x0000000000000002) }
    public static var CAP_SEEK_TELL: CapabilityRights { right(0, 0x0000000000000004) }
    public static var CAP_SEEK: CapabilityRights { .CAP_SEEK_TELL | right(0, 0x0000000000000008) }
    public static var CAP_PREAD: CapabilityRights { .CAP_SEEK | .CAP_READ }
    public static var CAP_PWRITE: CapabilityRights { .CAP_SEEK | .CAP_WRITE }
    public static var CAP_MMAP: CapabilityRights { right(0, 0x0000000000000010) }
    public static var CAP_MMAP_R: CapabilityRights { .CAP_MMAP | .CAP_SEEK | .CAP_READ }
    public static var CAP_MMAP_W: CapabilityRights { .CAP_MMAP | .CAP_SEEK | .CAP_WRITE }
    public static var CAP_MMAP_X: CapabilityRights { .CAP_MMAP | .CAP_SEEK | right(0, 0x0000000000000020) }
    public static var CAP_MMAP_RW: CapabilityRights { .CAP_MMAP_R | .CAP_MMAP_W }
    public static var CAP_MMAP_RX: CapabilityRights { .CAP_MMAP_R | .CAP_MMAP_X }
    public static var CAP_MMAP_WX: CapabilityRights { .CAP_MMAP_W | .CAP_MMAP_X }
    public static var CAP_MMAP_RWX: CapabilityRights { .CAP_MMAP_R | .CAP_MMAP_W | .CAP_MMAP_X }
    public static var CAP_CREATE: CapabilityRights { right(0, 0x0000000000000040) }
    public static var CAP_FEXECVE: CapabilityRights { right(0, 0x0000000000000080) }
    public static var CAP_FSYNC: CapabilityRights { right(0, 0x0000000000000100) }
    public static var CAP_FTRUNCATE: CapabilityRights { right(0, 0x0000000000000200) }
    public static var CAP_LOOKUP: CapabilityRights { right(0, 0x0000000000000400) }
    public static var CAP_FCHDIR: CapabilityRights { right(0, 0x0000000000000800) }
    public static var CAP_FCHFLAGS: CapabilityRights { right(0, 0x0000000000001000) }
    public static var CAP_CHFLAGSAT: CapabilityRights { .CAP_FCHFLAGS | .CAP_LOOKUP }
    public static var CAP_FCHMOD: CapabilityRights { right(0, 0x0000000000002000) }
    public static var CAP_FCHMODAT: CapabilityRights { .CAP_FCHMOD | .CAP_LOOKUP }
    public static var CAP_FCHOWN: CapabilityRights { right(0, 0x0000000000004000) }
    public static var CAP_FCHOWNAT: CapabilityRights { .CAP_FCHOWN | .CAP_LOOKUP }
    public static var CAP_FCNTL: CapabilityRights { right(0, 0x0000000000008000) }
    public static var CAP_FLOCK: CapabilityRights { right(0, 0x0000000000010000) }
    public static var CAP_FPATHCONF: CapabilityRights { right(0, 0x0000000000020000) }
    public static var CAP_FSCK: CapabilityRights { right(0, 0x0000000000040000) }
    public static var CAP_FSTAT: CapabilityRights { right(0, 0x0000000000080000) }
    public static var CAP_FSTATAT: CapabilityRights { .CAP_FSTAT | .CAP_LOOKUP }
    public static var CAP_FSTATFS: CapabilityRights { right(0, 0x0000000000100000) }
    public static var CAP_FUTIMES: CapabilityRights { right(0, 0x0000000000200000) }
    public static var CAP_FUTIMESAT: CapabilityRights { .CAP_FUTIMES | .CAP_LOOKUP }
    public static var CAP_LINKAT_TARGET: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000000400000) }
    public static var CAP_MKDIRAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000000800000) }
    public static var CAP_MKFIFOAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000001000000) }
    public static var CAP_MKNODAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000002000000) }
    public static var CAP_RENAMEAT_SOURCE: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000004000000) }
    public static var CAP_SYMLINKAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000008000000) }
    public static var CAP_UNLINKAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000000010000000) }
    public static var CAP_ACCEPT: CapabilityRights { right(0, 0x0000000020000000) }
    public static var CAP_BIND: CapabilityRights { right(0, 0x0000000040000000) }
    public static var CAP_CONNECT: CapabilityRights { right(0, 0x0000000080000000) }
    public static var CAP_GETPEERNAME: CapabilityRights { right(0, 0x0000000100000000) }
    public static var CAP_GETSOCKNAME: CapabilityRights { right(0, 0x0000000200000000) }
    public static var CAP_GETSOCKOPT: CapabilityRights { right(0, 0x0000000400000000) }
    public static var CAP_LISTEN: CapabilityRights { right(0, 0x0000000800000000) }
    public static var CAP_PEELOFF: CapabilityRights { right(0, 0x0000001000000000) }
    public static var CAP_RECV: CapabilityRights { .CAP_READ }
    public static var CAP_SEND: CapabilityRights { .CAP_WRITE }
    public static var CAP_SETSOCKOPT: CapabilityRights { right(0, 0x0000002000000000) }
    public static var CAP_SHUTDOWN: CapabilityRights { right(0, 0x0000004000000000) }
    public static var CAP_BINDAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000008000000000) }
    public static var CAP_CONNECTAT: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000010000000000) }
    public static var CAP_LINKAT_SOURCE: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000020000000000) }
    public static var CAP_RENAMEAT_TARGET: CapabilityRights { .CAP_LOOKUP | right(0, 0x0000040000000000) }
    public static var CAP_FCHROOT: CapabilityRights { right(0, 0x0000080000000000) }
    public static var CAP_SOCK_CLIENT: CapabilityRights { .CAP_CONNECT | .CAP_GETPEERNAME | .CAP_GETSOCKNAME | .CAP_GETSOCKOPT | .CAP_PEELOFF | .CAP_RECV | .CAP_SEND | .CAP_SETSOCKOPT | .CAP_SHUTDOWN }
    public static var CAP_SOCK_SERVER: CapabilityRights { .CAP_ACCEPT | .CAP_BIND | .CAP_GETPEERNAME | .CAP_GETSOCKNAME | .CAP_GETSOCKOPT | .CAP_LISTEN | .CAP_PEELOFF | .CAP_RECV | .CAP_SEND | .CAP_SETSOCKOPT | .CAP_SHUTDOWN }
    public static var CAP_MAC_GET: CapabilityRights { right(1, 0x0000000000000001) }
    public static var CAP_MAC_SET: CapabilityRights { right(1, 0x0000000000000002) }
    public static var CAP_SEM_GETVALUE: CapabilityRights { right(1, 0x0000000000000004) }
    public static var CAP_SEM_POST: CapabilityRights { right(1, 0x0000000000000008) }
    public static var CAP_SEM_WAIT: CapabilityRights { right(1, 0x0000000000000010) }
    public static var CAP_EVENT: CapabilityRights { right(1, 0x0000000000000020) }
    public static var CAP_KQUEUE_EVENT: CapabilityRights { right(1, 0x0000000000000040) }
    public static var CAP_IOCTL: CapabilityRights { right(1, 0x0000000000000080) }
    public static var CAP_TTYHOOK: CapabilityRights { right(1, 0x0000000000000100) }
    public static var CAP_PDGETPID: CapabilityRights { right(1, 0x0000000000000200) }
    public static var CAP_PDWAIT: CapabilityRights { right(1, 0x0000000000000400) }
    public static var CAP_PDKILL: CapabilityRights { right(1, 0x0000000000000800) }
    public static var CAP_EXTATTR_DELETE: CapabilityRights { right(1, 0x0000000000001000) }
    public static var CAP_EXTATTR_GET: CapabilityRights { right(1, 0x0000000000002000) }
    public static var CAP_EXTATTR_LIST: CapabilityRights { right(1, 0x0000000000004000) }
    public static var CAP_EXTATTR_SET: CapabilityRights { right(1, 0x0000000000008000) }
    public static var CAP_ACL_CHECK: CapabilityRights { right(1, 0x0000000000010000) }
    public static var CAP_ACL_DELETE: CapabilityRights { right(1, 0x0000000000020000) }
    public static var CAP_ACL_GET: CapabilityRights { right(1, 0x0000000000040000) }
    public static var CAP_ACL_SET: CapabilityRights { right(1, 0x0000000000080000) }
    public static var CAP_KQUEUE_CHANGE: CapabilityRights { right(1, 0x0000000000100000) }
    public static var CAP_KQUEUE: CapabilityRights { .CAP_KQUEUE_EVENT | .CAP_KQUEUE_CHANGE }
    public static var CAP_INOTIFY_ADD: CapabilityRights { right(1, 0x0000000000200000) }
    public static var CAP_INOTIFY_RM: CapabilityRights { right(1, 0x0000000000400000) }
    public static var CAP_PDDUPFD: CapabilityRights { right(1, 0x0000000000800000) }
    public static var CAP_PTRACE: CapabilityRights { right(1, 0x0000000001000000) }
    public static var CAP_POLL_EVENT: CapabilityRights { .CAP_EVENT }
}
