// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What the calls that change who a process is make of a credential, by stock's rules
// (sys/kern/kern_prot.c). Each takes the old one and gives a new one, or `EPERM` or `ENOMEM`
// and nothing. A nil is the -1 of the calls that take several: that one stays.
extension Credential {
    /// `setuid`. The real and the saved identity go along if the new one is the effective one
    /// already, or with privilege.
    public func settingUser(_ new: UInt32) throws(Errno) -> Credential {
        if new != realUser && new != savedUser && new != user { try check(.PRIV_CRED_SETUID) }
        var ids = identities
        if new == user || mayUse(.PRIV_CRED_SETUID) {
            ids.realUser = new
            ids.savedUser = new
        }
        ids.user = new
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `seteuid`.
    public func settingEffectiveUser(_ new: UInt32) throws(Errno) -> Credential {
        if new != realUser && new != savedUser { try check(.PRIV_CRED_SETEUID) }
        var ids = identities
        ids.user = new
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setgid`, as `setuid`. The privilege is the superuser's, who is known by the user.
    public func settingGroup(_ new: UInt32) throws(Errno) -> Credential {
        if new != realGroup && new != savedGroup && new != group { try check(.PRIV_CRED_SETGID) }
        var ids = identities
        if new == group || mayUse(.PRIV_CRED_SETGID) {
            ids.realGroup = new
            ids.savedGroup = new
        }
        ids.group = new
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setegid`.
    public func settingEffectiveGroup(_ new: UInt32) throws(Errno) -> Credential {
        if new != realGroup && new != savedGroup { try check(.PRIV_CRED_SETEGID) }
        var ids = identities
        ids.group = new
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setreuid`. The saved identity follows the effective one if a real one was given, or if
    /// the two differ afterwards.
    public func settingRealAndEffectiveUser(real: UInt32?, effective: UInt32?) throws(Errno) -> Credential {
        var isAllowed = true
        if let real { isAllowed = real == realUser || real == savedUser }
        if let effective {
            isAllowed = isAllowed && (effective == user || effective == realUser || effective == savedUser)
        }
        if !isAllowed { try check(.PRIV_CRED_SETREUID) }
        var ids = identities
        if let effective { ids.user = effective }
        if let real { ids.realUser = real }
        if real != nil || ids.user != ids.realUser { ids.savedUser = ids.user }
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setregid`.
    public func settingRealAndEffectiveGroup(real: UInt32?, effective: UInt32?) throws(Errno) -> Credential {
        var isAllowed = true
        if let real { isAllowed = real == realGroup || real == savedGroup }
        if let effective {
            isAllowed = isAllowed && (effective == group || effective == realGroup || effective == savedGroup)
        }
        if !isAllowed { try check(.PRIV_CRED_SETREGID) }
        var ids = identities
        if let effective { ids.group = effective }
        if let real { ids.realGroup = real }
        if real != nil || ids.group != ids.realGroup { ids.savedGroup = ids.group }
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setresuid`. Without privilege each may be any of the three that are there.
    public func settingAllUsers(real: UInt32?, effective: UInt32?, saved: UInt32?) throws(Errno) -> Credential {
        func isHeld(_ id: UInt32?) -> Bool {
            guard let id else { return true }
            return id == realUser || id == user || id == savedUser
        }
        if !(isHeld(real) && isHeld(effective) && isHeld(saved)) { try check(.PRIV_CRED_SETRESUID) }
        var ids = identities
        if let effective { ids.user = effective }
        if let real { ids.realUser = real }
        if let saved { ids.savedUser = saved }
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setresgid`.
    public func settingAllGroups(real: UInt32?, effective: UInt32?, saved: UInt32?) throws(Errno) -> Credential {
        func isHeld(_ id: UInt32?) -> Bool {
            guard let id else { return true }
            return id == realGroup || id == group || id == savedGroup
        }
        if !(isHeld(real) && isHeld(effective) && isHeld(saved)) { try check(.PRIV_CRED_SETRESGID) }
        var ids = identities
        if let effective { ids.group = effective }
        if let real { ids.realGroup = real }
        if let saved { ids.savedGroup = saved }
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// Whether running `file` asks for another identity: its set-user-ID or set-group-ID bit is
    /// on, and names somebody else.
    public func isOther(running file: FileAttributes) -> Bool {
        (file.setsUser && file.owner != user) || (file.setsGroup && file.group != group)
    }

    /// Whether running `file` gives that identity: stock's `credential_setid`, for which `execve`
    /// does more than change the credential. `isHonoured` is false for a process that is traced
    /// and for a file system mounted `nosuid`. Capability mode never gives one.
    public func takesIdentity(running file: FileAttributes, isHonoured: Bool) -> Bool {
        isHonoured && !isInCapabilityMode && isOther(running: file)
    }

    /// The credential for a process that runs `file`, or nil when it keeps this one. The saved
    /// identities follow the effective ones, whatever the file is.
    public func running(_ file: FileAttributes, isHonoured: Bool) throws(Errno) -> Credential? {
        var ids = identities
        if takesIdentity(running: file, isHonoured: isHonoured) {
            if file.setsUser { ids.user = file.owner }
            if file.setsGroup { ids.group = file.group }
        }
        ids.savedUser = ids.user
        ids.savedGroup = ids.group
        if ids == identities { return nil }
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// What `access` asks with: the real identities as the effective ones. Nil when they are the
    /// same.
    public func actingAsReal() throws(Errno) -> Credential? {
        if user == realUser && group == realGroup { return nil }
        var ids = identities
        ids.user = realUser
        ids.group = realGroup
        return try copy(ids, isInCapabilityMode: isInCapabilityMode)
    }

    /// `setgroups`: these are the supplementary groups now, in any order, repeated or not.
    /// `EINVAL` for more than `maximumGroups`, before anything else.
    public func settingSupplementaryGroups(_ list: Span<UInt32>) throws(Errno) -> Credential {
        if list.count > Self.maximumGroups { throw .EINVAL }
        try check(.PRIV_CRED_SETGROUPS)
        return Credential(identities, isInCapabilityMode: isInCapabilityMode, groups: try Self.ordered(list, from: 0))
    }

    /// `setgroups` of FreeBSD 14 and before: the first of the list is the effective group,
    /// and the others are the supplementary ones. An empty list leaves the effective group.
    public func settingGroupsWithEffectiveFirst(_ list: Span<UInt32>) throws(Errno) -> Credential {
        if list.count > Self.maximumGroups + 1 { throw .EINVAL }
        try check(.PRIV_CRED_SETGROUPS)
        var ids = identities
        var first = 0
        if list.count > 0 {
            try check(.PRIV_CRED_SETEGID)
            ids.group = list[0]
            first = 1
        }
        return Credential(ids, isInCapabilityMode: isInCapabilityMode, groups: try Self.ordered(list, from: first))
    }

    /// The same two for a list that is too long for a stack.
    public func settingSupplementaryGroups(_ list: borrowing Table<UInt32>) throws(Errno) -> Credential {
        if list.count > Self.maximumGroups { throw .EINVAL }
        try check(.PRIV_CRED_SETGROUPS)
        var table = try Table<UInt32>(capacity: list.count)
        for index in 0..<list.count { try table.append(list[index]) }
        return Credential(identities, isInCapabilityMode: isInCapabilityMode, groups: Self.ordered(table))
    }

    public func settingGroupsWithEffectiveFirst(_ list: borrowing Table<UInt32>) throws(Errno) -> Credential {
        if list.count > Self.maximumGroups + 1 { throw .EINVAL }
        try check(.PRIV_CRED_SETGROUPS)
        var ids = identities
        var first = 0
        if list.count > 0 {
            try check(.PRIV_CRED_SETEGID)
            ids.group = list[0]
            first = 1
        }
        var table = try Table<UInt32>(capacity: list.count - first)
        for index in first..<list.count { try table.append(list[index]) }
        return Credential(ids, isInCapabilityMode: isInCapabilityMode, groups: Self.ordered(table))
    }

    /// `list` from `first` on, sorted and without repeats.
    private static func ordered(_ list: Span<UInt32>, from first: Int) throws(Errno) -> Table<UInt32> {
        var table = try Table<UInt32>(capacity: list.count - first)
        for index in first..<list.count { try table.append(list[index]) }
        return ordered(table)
    }

    private static func ordered(_ unordered: consuming Table<UInt32>) -> Table<UInt32> {
        var table = unordered
        // Shell's sort: a program chooses the order, and need not be able to make it slow.
        var gap = 1
        while gap < table.count / 3 { gap = gap * 3 + 1 }
        while gap > 0 {
            var next = gap
            while next < table.count {
                let value = table[next]
                var place = next
                while place >= gap && table[place - gap] > value {
                    table[place] = table[place - gap]
                    place -= gap
                }
                table[place] = value
                next += 1
            }
            gap /= 3
        }
        var kept = 0
        for index in 0..<table.count where kept == 0 || table[index] != table[kept - 1] {
            table[kept] = table[index]
            kept += 1
        }
        while table.count > kept { _ = table.popLast() }
        return table
    }
}
