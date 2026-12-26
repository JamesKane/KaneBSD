// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Vfs

// Who the process is (sys/kern/kern_prot.c).

extension Caller {
    /// The process's credential becomes what `change` makes of it, and it is marked as one
    /// that changed it.
    fileprivate borrowing func identify(
        _ context: inout Sleepable, _ change: (borrowing Credential) throws(Errno) -> Credential
    ) throws(Failure) -> Reply {
        try or { () throws(Errno) in try changeCredential(marks: true, &context, change) }
        return .value(0)
    }
}

extension Setuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in try old.settingUser(id) }
    }
}

extension Seteuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in try old.settingEffectiveUser(id) }
    }
}

extension Setgid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in try old.settingGroup(id) }
    }
}

extension Setegid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in try old.settingEffectiveGroup(id) }
    }
}

extension Setreuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in
            try old.settingRealAndEffectiveUser(real: real, effective: effective)
        }
    }
}

extension Setregid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in
            try old.settingRealAndEffectiveGroup(real: real, effective: effective)
        }
    }
}

extension Setresuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in
            try old.settingAllUsers(real: real, effective: effective, saved: saved)
        }
    }
}

extension Setresgid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try caller.identify(&context) { (old) throws(Errno) in
            try old.settingAllGroups(real: real, effective: effective, saved: saved)
        }
    }
}

/// Stock stores each of the three that has a place, and says the first failure.
private func store(
    _ ids: (UInt32, UInt32, UInt32), at: (UserOutput, UserOutput, UserOutput), of caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) {
    var failure: Errno? = nil
    store(ids.0, at: at.0, of: caller, &context, &failure)
    store(ids.1, at: at.1, of: caller, &context, &failure)
    store(ids.2, at: at.2, of: caller, &context, &failure)
    if let failure { throw failure }
}

private func store(
    _ id: UInt32, at: UserOutput, of caller: borrowing Caller, _ context: inout Sleepable, _ failure: inout Errno?
) {
    if at.rawValue == 0 { return }
    do throws(Errno) {
        try copyOut(id, to: at, of: caller, &context)
    } catch {
        if failure == nil { failure = error }
    }
}

extension Getresuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let ids = (
            caller.file.credential.object.realUser, caller.file.credential.object.user,
            caller.file.credential.object.savedUser)
        try or { () throws(Errno) in try store(ids, at: (real, effective, saved), of: caller, &context) }
        return .value(0)
    }
}

extension Getresgid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let ids = (
            caller.file.credential.object.realGroup, caller.file.credential.object.group,
            caller.file.credential.object.savedGroup)
        try or { () throws(Errno) in try store(ids, at: (real, effective, saved), of: caller, &context) }
        return .value(0)
    }
}

/// The supplementary groups, after the effective one with `isEffectiveFirst`. A `size` of 0
/// asks only how many. Returns the count.
@inline(never) private func groups(
    _ size: Int32, _ list: UserOutput, isEffectiveFirst: Bool, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) -> Int {
    let count = caller.file.credential.object.supplementaryGroupCount + (isEffectiveFirst ? 1 : 0)
    if size == 0 { return count }
    if size < 0 || Int(size) < count { throw .EINVAL }
    var at = list.rawValue
    if isEffectiveFirst {
        try copyOut(caller.file.credential.object.group, to: UserOutput(truncatingIfNeeded: at), of: caller, &context)
        at &+= 4
    }
    for index in 0..<caller.file.credential.object.supplementaryGroupCount {
        try copyOut(
            caller.file.credential.object.supplementaryGroup(at: index), to: UserOutput(truncatingIfNeeded: at), of: caller, &context)
        at &+= 4
    }
    return count
}

extension Getgroups: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let count = try or { () throws(Errno) in
            try groups(size, list, isEffectiveFirst: false, caller, &context)
        }
        return .value(UInt(count))
    }
}

extension OldGetgroups: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let count = try or { () throws(Errno) in
            try groups(size, list, isEffectiveFirst: true, caller, &context)
        }
        return .value(UInt(count))
    }
}

/// `count` numbers of groups at `from`. `EFAULT`, `ENOMEM`.
private func readGroups(
    _ count: Int, from: UInt, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) -> Table<UInt32> {
    var table = try Table<UInt32>(capacity: max(count, 1))
    var at = from
    for _ in 0..<count {
        let group = try caller.space.object.read(UInt32.self, UserInput(truncatingIfNeeded: at), &context)
        try table.append(group)
        at &+= 4
    }
    return table
}

extension Setgroups: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let table = try or { () throws(Errno) in
            try readGroups(count, from: list.rawValue, of: caller, &context)
        }
        return try caller.identify(&context) { (old) throws(Errno) in try old.settingSupplementaryGroups(table) }
    }
}

extension OldSetgroups: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let table = try or { () throws(Errno) in
            try readGroups(count, from: list.rawValue, of: caller, &context)
        }
        return try caller.identify(&context) { (old) throws(Errno) in try old.settingGroupsWithEffectiveFirst(table) }
    }
}

// MARK: setcred

/// What `setcred` names: the fields of `struct setcred` that its flags say count.
private struct Wanted: BitwiseCopyable {
    var flags: UInt32 = 0
    var user: UInt32 = 0, realUser: UInt32 = 0, savedUser: UInt32 = 0
    var group: UInt32 = 0, realGroup: UInt32 = 0, savedGroup: UInt32 = 0

    func has(_ bit: UInt32) -> Bool { flags & bit != 0 }
}

/// The identities that the flags name, groups first.
private func applyIdentities(_ wanted: Wanted, to old: borrowing Credential) throws(Errno) -> Credential {
    let withGroups = try old.settingAllGroups(
        real: wanted.has(16) ? wanted.realGroup : nil, effective: wanted.has(8) ? wanted.group : nil,
        saved: wanted.has(32) ? wanted.savedGroup : nil)
    return try withGroups.settingAllUsers(
        real: wanted.has(2) ? wanted.realUser : nil, effective: wanted.has(1) ? wanted.user : nil,
        saved: wanted.has(4) ? wanted.savedUser : nil)
}

/// Stock's order: the groups before the users, as the right to change groups may go with the
/// user.
@inline(never) private func apply(
    _ wanted: Wanted, _ groups: borrowing Table<UInt32>, to old: borrowing Credential
) throws(Errno) -> Credential {
    // `SETCREDF_SUPP_GROUPS`.
    if wanted.has(64) { return try applyIdentities(wanted, to: try old.settingSupplementaryGroups(groups)) }
    return try applyIdentities(wanted, to: old)
}

extension Setcred: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try set(caller, &context) }
        return .value(0)
    }

    @inline(never) private borrowing func set(
        _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Errno) {
        // `struct setcred`: uid, ruid, svuid, gid, rgid, svgid, padding, the count of the
        // supplementary groups, their address and a MAC label.
        var words = InlineArray<6, UInt64>(repeating: 0)
        try copyIn(&words, count: 48, from: credential.rawValue, of: caller, &context)
        // `SETCREDF_*`.
        if flags & ~0xff != 0 { throw .EINVAL }
        var wanted = Wanted()
        wanted.flags = flags
        wanted.user = UInt32(truncatingIfNeeded: words[0])
        wanted.realUser = UInt32(truncatingIfNeeded: words[0] >> 32)
        wanted.savedUser = UInt32(truncatingIfNeeded: words[1])
        wanted.group = UInt32(truncatingIfNeeded: words[1] >> 32)
        wanted.realGroup = UInt32(truncatingIfNeeded: words[2])
        wanted.savedGroup = UInt32(truncatingIfNeeded: words[2] >> 32)
        var count = 0
        if wanted.has(64) {
            count = Int(words[3] >> 32)
            if count > mostGroups { throw .EINVAL }
        }
        let groups = try readGroups(count, from: UInt(words[4]), of: caller, &context)
        // There is no framework for labels.
        if wanted.has(128) { throw .EOPNOTSUPP }
        try caller.file.credential.object.check(.PRIV_CRED_SETCRED)
        try caller.changeCredential(marks: true, &context) { (old) throws(Errno) in
            try apply(wanted, groups, to: old)
        }
    }
}
