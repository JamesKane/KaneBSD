// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a valid entry of a program's page says.
public struct UserLeaf: Equatable, Sendable {
    public let physical: Address<Physical>
    /// What the CPU lets the program do. As with stock's pmap, that is `read` for every
    /// mapping, and `write` and `execute` as asked: a page asked to be written or run only
    /// can be read too.
    public let protection: Protection
    /// It is written to, or may have been: it is writable (docs/lld/address-spaces.md).
    public let isDirty: Bool
    public let type: MemoryType

    public init(_ physical: Address<Physical>, _ protection: Protection, isDirty: Bool, _ type: MemoryType) {
        self.physical = physical
        self.protection = protection
        self.isDirty = isDirty
        self.type = type
    }
}

/// An entry of level 0 in a program's half.
public enum UserEntry: Equatable, Sendable {
    case none
    /// No mapping, but the number of the frame that was mapped.
    case kept(Address<Physical>)
    case page(UserLeaf)
}
