// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What is to be done with a file: stock's `accmode_t`, with its numbers.
public struct AccessMode: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// `VEXEC`: to run a file, or to search a directory.
    public static var execute: AccessMode { AccessMode(rawValue: 0o100) }
    /// `VWRITE`.
    public static var write: AccessMode { AccessMode(rawValue: 0o200) }
    /// `VREAD`.
    public static var read: AccessMode { AccessMode(rawValue: 0o400) }
    /// `VADMIN`: what only the owner may do.
    public static var administer: AccessMode { AccessMode(rawValue: 0o10000) }
    /// `VAPPEND`: given together with `write`.
    public static var append: AccessMode { AccessMode(rawValue: 0o40000) }
}

/// What a file says about who may use it.
public struct FileAttributes: BitwiseCopyable, Sendable {
    public var owner: UInt32
    public var group: UInt32
    /// The low twelve bits of `st_mode`: the permissions, and what set-ID programs have.
    public var mode: UInt16
    public var isDirectory: Bool

    public init(owner: UInt32, group: UInt32, mode: UInt16, isDirectory: Bool) {
        self.owner = owner
        self.group = group
        self.mode = mode
        self.isDirectory = isDirectory
    }

    /// `S_ISUID` and `S_ISGID`.
    var setsUser: Bool { mode & 0o4000 != 0 }
    var setsGroup: Bool { mode & 0o2000 != 0 }
}

/// Stock's `vaccess`, for Unix permissions: whether all of `wanted` may be done. `EPERM` when
/// it may not and `administer` was wanted, else `EACCES`.
public func checkAccess(_ wanted: AccessMode, to file: FileAttributes, by credential: borrowing Credential)
    throws(Errno) {
    var granted: AccessMode
    // One class of the three counts: an owner is not helped by what the group may do.
    let bits: UInt16
    if credential.user == file.owner {
        granted = .administer
        bits = file.mode >> 6
    } else {
        granted = .none
        bits = credential.isMember(of: file.group) ? file.mode >> 3 : file.mode
    }
    if bits & 1 != 0 { granted = granted | .execute }
    if bits & 4 != 0 { granted = granted | .read }
    if bits & 2 != 0 { granted = granted | .write | .append }
    if granted.contains(wanted) { return }

    // Privilege gives what the permissions have not.
    func add(_ mode: AccessMode, with privilege: Privilege, gives: AccessMode) {
        if wanted.contains(mode) && !granted.contains(mode) && credential.mayUse(privilege) {
            granted = granted | gives
        }
    }
    if file.isDirectory {
        add(.execute, with: .PRIV_VFS_LOOKUP, gives: .execute)
    } else if file.mode & 0o111 != 0 {
        // Even the superuser cannot run a file that nobody may run.
        add(.execute, with: .PRIV_VFS_EXEC, gives: .execute)
    }
    add(.read, with: .PRIV_VFS_READ, gives: .read)
    add(.write, with: .PRIV_VFS_WRITE, gives: .write | .append)
    add(.administer, with: .PRIV_VFS_ADMIN, gives: .administer)
    if granted.contains(wanted) { return }
    throw wanted.contains(.administer) ? .EPERM : .EACCES
}

/// Whether `file` may be taken out of `directory`, or be replaced there, by the *sticky* bit
/// (`S_ISTXT`): in such a directory only the file's owner and the directory's may. `EPERM`.
/// Permission to write the directory is asked for apart from this.
public func checkRemoval(of file: FileAttributes, from directory: FileAttributes, by credential: borrowing Credential)
    throws(Errno) {
    if directory.mode & 0o1000 == 0 { return }
    if credential.user == directory.owner || credential.user == file.owner { return }
    if credential.mayUse(.PRIV_VFS_ADMIN) { return }
    throw .EPERM
}
