// SPDX-License-Identifier: BSD-2-Clause

// What becomes of a signal, as functions over values: stock's `tdsendsignal`, `issignal` and
// `sigprocess`. services/process has the queues, the threads and the locks.
import KernelFoundation

/// What of a process decides beside the actions.
public struct SignalCondition: BitFlags {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// Process 0 or 1: it takes no default action.
    public static var system: SignalCondition { SignalCondition(rawValue: 1) }
    /// Its group is orphaned: a terminal does not stop it.
    public static var orphaned: SignalCondition { SignalCondition(rawValue: 2) }
    /// From the exit on it takes no signals.
    public static var exiting: SignalCondition { SignalCondition(rawValue: 4) }
    /// Its memory is its parent's (`vfork`): it does not stop.
    public static var borrowing: SignalCondition { SignalCondition(rawValue: 8) }
    public static var stopped: SignalCondition { SignalCondition(rawValue: 16) }
}

/// What it means to take a pending signal.
public enum Taking: Equatable, BitwiseCopyable, Sendable {
    /// The handler runs.
    case handle
    case end(hasCore: Bool)
    /// The process stops, by the default action.
    case stop
    /// It is thrown away: ignored, or a stop that does not happen.
    case discard
    /// It stays pending, and counts as none.
    case hold
}

/// What a thread that looks finds.
public struct NextSignal: Equatable, Sendable {
    /// These are removed from the thread's and the process's pending ones.
    public var discarded = SignalSet.none
    /// Nil: none to act on.
    public var signal: Signal? = nil
    /// Of `signal`: `handle`, `end` or `stop`.
    public var taking = Taking.discard
}

/// What posting a signal does.
public struct Posted: Equatable, Sendable {
    /// Removed from the pending ones of the process and of all its threads.
    public var removes = SignalSet.none
    /// It becomes pending.
    public var keeps = false
    /// A thread that does not block it is to look.
    public var notifies = false
    /// A stopped process goes on: `SIGCONT` and `SIGKILL`.
    public var resumes = false
}

extension SignalSet {
    /// Stock's `stopsigmask`.
    public static var stops: SignalSet {
        SignalSet(.stop) | SignalSet(.terminalStop) | SignalSet(.terminalInput) | SignalSet(.terminalOutput)
    }
}

extension SignalAction {
    /// Stock's `ps_sigignore`: a signal with such an action is thrown away when it is posted.
    /// `SIGCONT` is never in it, since it must make the process go on.
    public func ignores(_ signal: Signal) -> Bool {
        signal != .resume && (isIgnore || (isDefault && signal.defaultAction == .ignore))
    }
}

/// Stock's `sigprocess`, and the stop signals that its `issignal` leaves alone for a process
/// that borrows its memory.
public func taking(_ signal: Signal, _ action: SignalAction, _ condition: SignalCondition) -> Taking {
    if condition.contains(.borrowing) && signal.defaultAction == .stop { return .hold }
    if action.ignores(signal) || condition.contains(.exiting) { return .discard }
    // A process that is stopped acts on nothing, but it can be killed, and it does not stop
    // again.
    if condition.contains(.stopped) && signal != .kill {
        return action.isDefault && signal.defaultAction == .stop ? .discard : .hold
    }
    if action.isCaught { return .handle }
    // `SIG_IGN` is left only for `SIGCONT`.
    if action.isIgnore || condition.contains(.system) { return .discard }
    switch signal.defaultAction {
    case .stop: return condition.contains(.orphaned) && signal.isTerminalStop ? .discard : .stop
    case .ignore, .resume: return .discard
    case .end: return .end(hasCore: false)
    case .endWithCore: return .end(hasCore: true)
    }
}

/// The signal that a thread acts on next: the lowest of its own and its process's pending
/// ones that it does not block. Stock's `issignal`. `blocked` is its mask, or all signals
/// but `SIGKILL` and `SIGSTOP` while it blocks them by `sigfastblock`.
public func nextSignal(
    own: SignalSet, process: SignalSet, blocked: SignalSet, _ condition: SignalCondition,
    _ action: (Signal) -> SignalAction
) -> NextSignal {
    var next = NextSignal()
    var left = (own | process).subtracting(blocked.asMask)
    // Stock's `SIG_STOPSIGMASK`: caught ones too.
    if condition.contains(.borrowing) { left = left.subtracting(.stops) }
    while let signal = left.first {
        left.remove(signal)
        let what = taking(signal, action(signal), condition)
        switch what {
        case .discard: next.discarded.insert(signal)
        case .hold: break
        default:
            next.signal = signal
            next.taking = what
            return next
        }
    }
    return next
}

/// Stock's `tdsendsignal`. `isBlocked`: by the thread that it is for, or by all that it
/// could be for.
public func posting(_ signal: Signal, _ action: SignalAction, isBlocked: Bool, _ condition: SignalCondition) -> Posted {
    var posted = Posted()
    if condition.contains(.exiting) || action.ignores(signal) { return posted }
    // Without a handler and not blocked, so its default action is done, or nothing.
    let isDefault = !isBlocked && !action.isCaught
    if signal == .resume {
        posted.removes = .stops
    } else if signal.defaultAction == .stop {
        if signal.isTerminalStop && condition.contains(.orphaned) && isDefault && action.isDefault { return posted }
        posted.removes = SignalSet(.resume)
    }
    posted.keeps = true
    posted.notifies = !isBlocked
    let isStopped = condition.contains(.stopped)
    if isStopped && (signal == .resume || signal == .kill) {
        posted.resumes = true
        if signal == .resume && isDefault { (posted.keeps, posted.notifies) = (false, false) }
        return posted
    }
    if isBlocked { return posted }
    if isStopped {
        // Already stopped: a second stop would confuse the shell.
        if signal.defaultAction == .stop { (posted.keeps, posted.notifies) = (false, false) }
    } else if isDefault {
        // Stock's `P_PPWAIT`: it stays pending until the memory is given back.
        if signal.defaultAction == .stop && condition.contains(.borrowing) { posted.notifies = false }
        if signal == .resume { (posted.keeps, posted.notifies) = (false, false) }
    }
    return posted
}
