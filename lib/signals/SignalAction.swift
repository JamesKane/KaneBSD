// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// `sa_flags`.
public struct SignalFlags: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var onStack: SignalFlags { SignalFlags(rawValue: 0x01) }
    public static var restart: SignalFlags { SignalFlags(rawValue: 0x02) }
    public static var resetHandler: SignalFlags { SignalFlags(rawValue: 0x04) }
    public static var noChildStop: SignalFlags { SignalFlags(rawValue: 0x08) }
    public static var noDefer: SignalFlags { SignalFlags(rawValue: 0x10) }
    public static var noChildWait: SignalFlags { SignalFlags(rawValue: 0x20) }
    public static var information: SignalFlags { SignalFlags(rawValue: 0x40) }
    public static var all: SignalFlags { SignalFlags(rawValue: 0x7f) }
}

/// What a process does with one signal: the values of `struct sigaction`.
public struct SignalAction: Equatable, BitwiseCopyable, Sendable {
    /// 0 is `SIG_DFL` and 1 is `SIG_IGN`. Else the address of the handler.
    public var handler: UInt64
    public var flags: SignalFlags
    /// What is blocked beside the thread's own mask while the handler runs.
    public var mask: SignalSet

    public init(handler: UInt64 = 0, flags: SignalFlags = .none, mask: SignalSet = .none) {
        self.handler = handler
        self.flags = flags
        self.mask = mask
    }

    public var isDefault: Bool { handler == 0 }
    public var isIgnore: Bool { handler == 1 }
    public var isCaught: Bool { handler > 1 }

    /// This action as stock keeps it for `signal`, and gives it back. `EINVAL` for flags that
    /// do not exist, though only with a handler, and for an action for `SIGKILL` or `SIGSTOP`.
    public func checked(for signal: Signal) throws(Errno) -> SignalAction {
        if isCaught && !SignalFlags.all.contains(flags) { throw .EINVAL }
        if signal.cannotBeCaught && !isDefault { throw .EINVAL }
        var kept = flags.rawValue & SignalFlags.all.rawValue
        if !isCaught { kept &= ~SignalFlags.information.rawValue }
        if signal != .child { kept &= ~(SignalFlags.noChildStop | .noChildWait).rawValue }
        return SignalAction(handler: handler, flags: SignalFlags(rawValue: kept), mask: mask.asMask)
    }
}

/// A process's actions. They have memory of their own: 4 KiB is too much for a kernel stack.
public struct SignalActions: ~Copyable {
    private var actions: Table<SignalAction>

    /// The default for each. `ENOMEM`.
    public init() throws(Errno) { try self.init { _ in SignalAction() } }

    private init(_ action: (Signal) -> SignalAction) throws(Errno) {
        // Filled before it is the field: Swift cannot end a value that is half made.
        var table = try Table<SignalAction>(capacity: Int(Signal.last))
        for number in 1...Signal.last { try table.append(action(Signal(number)!)) }
        actions = table
    }

    /// The child's, after `fork`.
    public borrowing func copy() throws(Errno) -> SignalActions {
        try SignalActions { self[$0] }
    }

    public subscript(_ signal: Signal) -> SignalAction {
        get { actions[Int(signal.rawValue) - 1] }
        set { actions[Int(signal.rawValue) - 1] = newValue }
    }
}
