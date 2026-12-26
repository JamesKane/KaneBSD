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

    /// Without arguments, what a signal has that no `sigaction` was called for: stock reports
    /// `SA_RESTART` for it, and calls that it interrupts begin again.
    public init(handler: UInt64 = 0, flags: SignalFlags = .restart, mask: SignalSet = .none) {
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

    /// The same into a table that was made before: `fork` copies under the parent's lock.
    public mutating func copy(from other: borrowing SignalActions) {
        for number in 1...Signal.last { self[Signal(number)!] = other[Signal(number)!] }
    }

    public subscript(_ signal: Signal) -> SignalAction {
        get { actions[Int(signal.rawValue) - 1] }
        set { actions[Int(signal.rawValue) - 1] = newValue }
    }
}

// What changes a process's actions. Each returns the signals whose pending ones are thrown
// away, of the process and of all its threads.
extension SignalActions {
    /// `sigaction`: stock's `kern_sigaction`. `EINVAL`. `isFirstProcess`: it may not have its
    /// children collected for it, since whom they go to is itself.
    public mutating func set(
        _ action: SignalAction, for signal: Signal, isFirstProcess: Bool
    ) throws(Errno) -> SignalSet {
        var kept = try action.checked(for: signal)
        if isFirstProcess { kept.flags = SignalFlags(rawValue: kept.flags.rawValue & ~SignalFlags.noChildWait.rawValue) }
        self[signal] = kept
        // `SIGCONT` too, though it is not in the set of the ignored ones.
        let isIgnored = kept.isIgnore || (kept.isDefault && Self.isIgnoredByDefault(signal))
        return isIgnored ? SignalSet(signal) : .none
    }

    private static func isIgnoredByDefault(_ signal: Signal) -> Bool {
        signal.defaultAction == .ignore || signal.defaultAction == .resume
    }

    /// Stock's `sigdflt`: the mask and the other flags stay, and `sigaction` reports them.
    private mutating func reset(_ signal: Signal) {
        var action = self[signal]
        action.handler = 0
        action.flags = SignalFlags(rawValue: action.flags.rawValue & ~SignalFlags.information.rawValue)
        self[signal] = action
    }

    /// Stock's `sig_drop_caught`: the child of `RFSPAWN`, and `execve`'s first part.
    public mutating func dropCaught() -> SignalSet {
        var thrown = SignalSet.none
        for number in 1...Signal.last {
            let signal = Signal(number)!
            if !self[signal].isCaught { continue }
            reset(signal)
            if Self.isIgnoredByDefault(signal) { thrown.insert(signal) }
        }
        return thrown
    }

    /// Stock's `execsigs`. The mask and the pending signals stay with the thread; its
    /// alternate stack goes.
    public mutating func resetForExecution() -> SignalSet {
        let thrown = dropCaught()
        var child = self[.child]
        child.flags = SignalFlags(rawValue: child.flags.rawValue & ~SignalFlags.noChildWait.rawValue)
        if child.isIgnore { child.handler = 0 }
        self[.child] = child
        return thrown
    }

    /// What a delivery does, after the old mask went into the signal's frame: stock's
    /// `postsig_done`. Returns the action as it was, and the thread's mask for the handler.
    /// The caller passes on what `mask` newly blocks.
    public mutating func deliver(_ signal: Signal, mask: SignalSet) -> (action: SignalAction, mask: SignalSet) {
        let action = self[signal]
        var blocked = mask | action.mask
        if !action.flags.contains(.noDefer) { blocked.insert(signal) }
        if action.flags.contains(.resetHandler) { reset(signal) }
        return (action, blocked.asMask)
    }

    /// Nobody waits for the children of this process: they go to its reaper.
    public var leavesNoZombies: Bool { self[.child].isIgnore || self[.child].flags.contains(.noChildWait) }
    /// It is sent `SIGCHLD` when a child stops or goes on.
    public var hearsOfStops: Bool { !self[.child].flags.contains(.noChildStop) }
}
