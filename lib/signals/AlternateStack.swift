// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// A thread's `sigaltstack`. The address and size stay when it is turned off, as stock's,
/// which tells them in a signal's frame and to whoever asks.
public struct AlternateStack: Equatable, BitwiseCopyable, Sendable {
    public var address: UInt64
    public var size: UInt64
    public var isEnabled: Bool

    public static var none: AlternateStack { AlternateStack(address: 0, size: 0, isEnabled: false) }
    public init(address: UInt64, size: UInt64, isEnabled: Bool = true) {
        self.address = address
        self.size = size
        self.isEnabled = isEnabled
    }

    /// `SS_ONSTACK` and `SS_DISABLE`. FreeBSD has no `SS_AUTODISARM`: it is a flag like any
    /// other that does not exist.
    public static var onStack: Int32 { 1 }
    public static var disabled: Int32 { 4 }

    /// Stock's `sigonstack`: from the first byte to the one before the end.
    public func holds(_ stackPointer: UInt64) -> Bool {
        isEnabled && stackPointer >= address && stackPointer < address &+ size
    }

    /// What `sigaltstack` returns, and a signal's `uc_stack` has, where the program's stack
    /// pointer is `stackPointer`.
    public func report(at stackPointer: UInt64) -> (address: UInt64, size: UInt64, flags: Int32) {
        (address, size, !isEnabled ? Self.disabled : holds(stackPointer) ? Self.onStack : 0)
    }

    /// Stock's `kern_sigaltstack` with a new stack. `EPERM` while it runs on the old one,
    /// `EINVAL` for another flag than `SS_DISABLE`, `ENOMEM` below `minimum`, which is the
    /// ISA's `MINSIGSTKSZ`.
    public mutating func change(
        address: UInt64, size: UInt64, flags: Int32, at stackPointer: UInt64, minimum: UInt64
    ) throws(Errno) {
        if holds(stackPointer) { throw .EPERM }
        if flags & ~Self.disabled != 0 { throw .EINVAL }
        if flags & Self.disabled != 0 {
            isEnabled = false
            return
        }
        if size < minimum { throw .ENOMEM }
        self = AlternateStack(address: address, size: size)
    }
}
