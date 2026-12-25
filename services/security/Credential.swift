// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Who a process acts as: stock's `ucred`. It never changes once it is made. A process that
/// becomes somebody else gets a new one, and a call keeps the one that it began with.
///
/// The login class, the jail, the label and the audit identity come with what uses them.
public struct Credential: Counted, ~Copyable {
    /// Stock's `NGROUPS_MAX`, its `kern.ngroups` by default: further groups, the effective one
    /// not counted.
    public static var maximumGroups: Int { 1023 }

    public let references = RefCount()
    /// Whose rights it has.
    public let user: UInt32
    public let group: UInt32
    /// Who started it.
    public let realUser: UInt32
    public let realGroup: UInt32
    /// Who it may become again.
    public let savedUser: UInt32
    public let savedGroup: UInt32
    public let isInCapabilityMode: Bool
    /// The supplementary groups, in rising order and each once. A table takes no memory when it
    /// is empty, and says so when there is none.
    private let groups: Table<UInt32>

    /// One without supplementary groups.
    public init(
        user: UInt32, group: UInt32, realUser: UInt32, realGroup: UInt32, savedUser: UInt32, savedGroup: UInt32,
        isInCapabilityMode: Bool
    ) {
        let none: Table<UInt32>
        do throws(Errno) { none = try Table(capacity: 0) } catch { panic("an empty table takes no memory") }
        self.init(
            Identities(
                user: user, group: group, realUser: realUser, realGroup: realGroup, savedUser: savedUser,
                savedGroup: savedGroup),
            isInCapabilityMode: isInCapabilityMode, groups: none)
    }

    init(_ ids: Identities, isInCapabilityMode: Bool, groups: consuming Table<UInt32>) {
        user = ids.user
        group = ids.group
        realUser = ids.realUser
        realGroup = ids.realGroup
        savedUser = ids.savedUser
        savedGroup = ids.savedGroup
        self.isInCapabilityMode = isInCapabilityMode
        self.groups = groups
    }

    /// The kernel's own, and that of the first process.
    public static func root() -> Credential {
        Credential(user: 0, group: 0, realUser: 0, realGroup: 0, savedUser: 0, savedGroup: 0, isInCapabilityMode: false)
    }

    public var supplementaryGroupCount: Int { groups.count }

    /// `index` is below `supplementaryGroupCount`.
    public func supplementaryGroup(at index: Int) -> UInt32 { groups[index] }

    public func isSupplementaryMember(of wanted: UInt32) -> Bool {
        var low = 0
        var high = groups.count
        while low < high {
            let middle = (low + high) / 2
            if groups[middle] < wanted { low = middle + 1 } else { high = middle }
        }
        return low < groups.count && groups[low] == wanted
    }

    /// Stock's `groupmember`: the effective group or a supplementary one.
    public func isMember(of wanted: UInt32) -> Bool { wanted == group || isSupplementaryMember(of: wanted) }

    var identities: Identities {
        Identities(
            user: user, group: group, realUser: realUser, realGroup: realGroup, savedUser: savedUser,
            savedGroup: savedGroup)
    }

    /// Whether the six identities are the same. Stock marks a process whose identities have
    /// changed (`P_SUGID`): after a `set…id` that is when this says no. `setgroups` marks it
    /// always.
    public func hasSameIdentities(as other: borrowing Credential) -> Bool { identities == other.identities }

    /// A new one with these identities and everything else as here. `ENOMEM`, and nothing is
    /// lost.
    func copy(_ ids: Identities, isInCapabilityMode: Bool) throws(Errno) -> Credential {
        var copied = try Table<UInt32>(capacity: groups.count)
        for index in 0..<groups.count { try copied.append(groups[index]) }
        return Credential(ids, isInCapabilityMode: isInCapabilityMode, groups: copied)
    }

    /// What `cap_enter` makes. There is no way back.
    public func enteringCapabilityMode() throws(Errno) -> Credential {
        try copy(identities, isInCapabilityMode: true)
    }
}

struct Identities: Equatable, BitwiseCopyable {
    var user, group, realUser, realGroup, savedUser, savedGroup: UInt32
}
