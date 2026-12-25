// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Who a process acts as: stock's `ucred`. It never changes once it is made. A process that
/// becomes somebody else gets a new one, and a call keeps the one that it began with.
///
/// Further groups, the login class, the jail, the label and the audit identity come with
/// what uses them.
public struct Credential: Counted, ~Copyable {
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

    public init(
        user: UInt32, group: UInt32, realUser: UInt32, realGroup: UInt32, savedUser: UInt32, savedGroup: UInt32,
        isInCapabilityMode: Bool
    ) {
        self.user = user
        self.group = group
        self.realUser = realUser
        self.realGroup = realGroup
        self.savedUser = savedUser
        self.savedGroup = savedGroup
        self.isInCapabilityMode = isInCapabilityMode
    }

    /// The kernel's own, and that of the first process.
    public static func root() -> Credential {
        Credential(user: 0, group: 0, realUser: 0, realGroup: 0, savedUser: 0, savedGroup: 0, isInCapabilityMode: false)
    }
}
