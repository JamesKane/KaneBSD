// SPDX-License-Identifier: BSD-2-Clause

/// A signal's number, from 1 to 128. The names are those of `sys/signal.h` without `SIG`.
public struct Signal: Equatable, BitwiseCopyable, Sendable {
    public let rawValue: Int32

    /// `_SIG_MAXSIG`.
    public static var last: Int32 { 128 }

    /// Nil for a number that no signal has, such as `kill`'s 0.
    public init?(_ number: Int32) {
        guard number >= 1 && number <= Self.last else { return nil }
        rawValue = number
    }
    private init(known number: Int32) { rawValue = number }

    public static var hangup: Signal { Signal(known: 1) }
    public static var interrupt: Signal { Signal(known: 2) }
    public static var quit: Signal { Signal(known: 3) }
    public static var illegalInstruction: Signal { Signal(known: 4) }
    public static var trap: Signal { Signal(known: 5) }
    public static var abort: Signal { Signal(known: 6) }
    public static var emulation: Signal { Signal(known: 7) }
    public static var arithmetic: Signal { Signal(known: 8) }
    public static var kill: Signal { Signal(known: 9) }
    public static var bus: Signal { Signal(known: 10) }
    public static var segmentation: Signal { Signal(known: 11) }
    public static var systemCall: Signal { Signal(known: 12) }
    public static var pipe: Signal { Signal(known: 13) }
    public static var alarm: Signal { Signal(known: 14) }
    public static var terminate: Signal { Signal(known: 15) }
    public static var urgent: Signal { Signal(known: 16) }
    public static var stop: Signal { Signal(known: 17) }
    public static var terminalStop: Signal { Signal(known: 18) }
    public static var resume: Signal { Signal(known: 19) }
    public static var child: Signal { Signal(known: 20) }
    public static var terminalInput: Signal { Signal(known: 21) }
    public static var terminalOutput: Signal { Signal(known: 22) }
    public static var io: Signal { Signal(known: 23) }
    public static var cpuTime: Signal { Signal(known: 24) }
    public static var fileSize: Signal { Signal(known: 25) }
    public static var virtualAlarm: Signal { Signal(known: 26) }
    public static var profiling: Signal { Signal(known: 27) }
    public static var windowSize: Signal { Signal(known: 28) }
    public static var information: Signal { Signal(known: 29) }
    public static var user1: Signal { Signal(known: 30) }
    public static var user2: Signal { Signal(known: 31) }

    /// What a signal does to a process that has set no action for it.
    public enum DefaultAction: Equatable, Sendable {
        case end, endWithCore, stop, ignore
        /// Goes on, which `SIGCONT` does whatever its action is. Nothing beside that.
        case resume
    }

    /// Stock's `sigproptbl`. It does not list the numbers from 32 on, but its `issignal` returns
    /// them like others, and `postsig` then ends the process.
    public var defaultAction: DefaultAction {
        switch rawValue {
        case 3...8, 10...12: .endWithCore
        case 17, 18, 21, 22: .stop
        case 19: .resume
        case 16, 20, 23, 28, 29: .ignore
        default: .end
        }
    }

    /// `SIGTSTP`, `SIGTTIN` and `SIGTTOU`: they do not stop an orphaned group.
    public var isTerminalStop: Bool { rawValue == 18 || rawValue == 21 || rawValue == 22 }

    /// `SIGKILL` and `SIGSTOP`, which cannot be caught, blocked or ignored.
    public var cannotBeCaught: Bool { rawValue == 9 || rawValue == 17 }
}
