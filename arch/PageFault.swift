// SPDX-License-Identifier: BSD-2-Clause

/// An access that the page tables do not allow.
public struct PageFault {
    public enum Wanted: Sendable { case read, write, execute }

    public let address: UInt64
    public let wanted: Wanted
    public let isFromUser: Bool
    /// Whether there is a mapping, which forbids this. Nil: the CPU does not say.
    public let isPresent: Bool?

    public init(address: UInt64, wanted: Wanted, isFromUser: Bool, isPresent: Bool?) {
        self.address = address
        self.wanted = wanted
        self.isFromUser = isFromUser
        self.isPresent = isPresent
    }
}
