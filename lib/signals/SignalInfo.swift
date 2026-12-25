// SPDX-License-Identifier: BSD-2-Clause

/// What a handler is told about a signal: the values of `siginfo_t`. Its layout there is
/// L6's affair.
public struct SignalInfo: Equatable, BitwiseCopyable, Sendable {
    /// `si_code`: one of these, or a number that belongs to the signal, such as `FPE_INTDIV`.
    public struct Code: Equatable, BitwiseCopyable, Sendable {
        public let rawValue: Int32
        public init(rawValue: Int32) { self.rawValue = rawValue }
        /// `SI_NOINFO`: also what is told when there was no memory for more.
        public static var none: Code { Code(rawValue: 0) }
        public static var user: Code { Code(rawValue: 0x10001) }
        public static var queue: Code { Code(rawValue: 0x10002) }
        public static var timer: Code { Code(rawValue: 0x10003) }
        public static var kernel: Code { Code(rawValue: 0x10006) }
        public static var thread: Code { Code(rawValue: 0x10007) }
        // Of `SIGCHLD`.
        public static var exited: Code { Code(rawValue: 1) }
        public static var killed: Code { Code(rawValue: 2) }
        public static var dumped: Code { Code(rawValue: 3) }
        public static var trapped: Code { Code(rawValue: 4) }
        public static var stopped: Code { Code(rawValue: 5) }
        public static var continued: Code { Code(rawValue: 6) }
    }

    public var signal: Signal
    public var code: Code
    public var error: Int32 = 0
    /// Who sent it, or the child that a `SIGCHLD` is about, and its real user.
    public var process: Int32 = 0
    public var user: UInt32 = 0
    /// A child's exit status, or the signal that ended or stopped it.
    public var status: Int32 = 0
    /// Of a fault.
    public var address: UInt64 = 0
    /// `sigqueue`'s.
    public var value: UInt64 = 0
    /// The first eight bytes of `_reason`: the trap's number, the timer's with its overrun, or
    /// the call that capability mode refused.
    public var reason: UInt64 = 0

    public init(_ signal: Signal, _ code: Code) {
        self.signal = signal
        self.code = code
    }
}
