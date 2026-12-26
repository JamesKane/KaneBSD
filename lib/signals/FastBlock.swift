// SPDX-License-Identifier: BSD-2-Clause

/// A thread's `sigfastblock`: a word of the program's that holds all signals back but
/// `SIGKILL` and `SIGSTOP` while its count is not zero, so that libthr blocks them without
/// a call. The kernel reads the word only on the way back with a signal waiting, and in its
/// own calls about it.
public struct FastBlock: Equatable, BitwiseCopyable, Sendable {
    /// Nil: none has been given.
    public var word: UInt64? = nil
    /// The count, as it was read last.
    public var value: UInt32 = 0
    /// A signal was held back, and the word is to say so.
    public var isPending = false
    public init() {}

    /// `SIGFASTBLOCK_PEND`: libthr unblocks by a call when it finds this.
    public static var pendingBit: UInt32 { 0x1 }
    /// `SIGFASTBLOCK_FLAGS`: the bits that are no part of the count.
    public static var flagBits: UInt32 { 0xf }

    public mutating func read(_ found: UInt32) { value = found & ~Self.flagBits }

    /// What it holds back beside the mask.
    public var blocked: SignalSet { value == 0 ? .none : SignalSet.all.asMask }
}
