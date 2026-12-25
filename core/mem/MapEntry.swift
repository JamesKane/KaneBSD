// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// What the entries of a program's map say (docs/lld/address-spaces.md, The parts).

/// What a fork makes of an entry: `minherit`'s words.
public enum Inheritance: UInt8, Sendable { case share, copy, none, zero }

extension PageSpan {
    /// Where the span begins in a program's half, whose pages are far below 1 << 52.
    public var address: Address<UserVirtual> { Address(first << 12) }
}
