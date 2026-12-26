// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Arch
import Core
import KernelFoundation
import Processes
import SignalFrame
import Signals

// The signal calls (sys/kern/kern_sig.c). Sets, actions and `siginfo_t` cross as words, so
// that no byte of the kernel's stack goes with them.

/// A `sigset_t`, four `uint32_t`: the low signals are in the first two.
private func readSet(
    _ from: UserInput, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) -> SignalSet {
    var words = InlineArray<2, UInt64>(repeating: 0)
    try copyIn(&words, count: 16, from: from.rawValue, of: caller, &context)
    return SignalSet(low: words[0], high: words[1])
}

private func write(
    _ set: SignalSet, to: UserOutput, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    var words = InlineArray<2, UInt64>(repeating: set.low)
    words[1] = set.high
    try copyOut(words, to: to.rawValue, of: caller, &context)
}

/// `siginfo_t`: signo, errno, code, pid, uid, status, addr, value and reason, in 80 bytes.
func signalInformation(
    signal: Int32, error: Int32 = 0, code: Int32, process: Int32, user: UInt32, status: Int32,
    address: UInt64 = 0, value: UInt64 = 0, reason: UInt64 = 0
) -> InlineArray<10, UInt64> {
    var words = InlineArray<10, UInt64>(repeating: 0)
    words[0] = pair(signal, error)
    words[1] = pair(code, process)
    words[2] = pair(Int32(bitPattern: user), status)
    words[3] = address
    words[4] = value
    words[5] = reason
    return words
}

private func pair(_ low: Int32, _ high: Int32) -> UInt64 {
    UInt64(UInt32(bitPattern: low)) | UInt64(UInt32(bitPattern: high)) << 32
}

private func write(
    _ info: SignalInfo, to: UserOutput, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let words = signalInformation(
        signal: info.signal.rawValue, error: info.error, code: info.code.rawValue, process: info.process,
        user: info.user, status: info.status, address: info.address, value: info.value, reason: info.reason)
    try copyOut(words, to: to.rawValue, of: caller, &context)
}

extension Kill: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try sendSignal(number, to: pid, from: caller.process, &context) }
        return .value(0)
    }
}

extension Sigqueue: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in
                try thread.queueSignal(number, to: pid, isThread: isThread, value: value, &context)
            }
        }
        return .value(0)
    }
}

extension ThrKill: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in try thread.signalThread(self.thread, of: nil, number, &context) }
        }
        return .value(0)
    }
}

extension ThrKill2: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in try thread.signalThread(self.thread, of: pid, number, &context) }
        }
        return .value(0)
    }
}

extension Sigaction: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try act(number, new, old, caller, &context)
        return .value(0)
    }

    @inline(never) private borrowing func act(
        _ number: Int32, _ new: UserInput, _ old: UserOutput, _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Failure) {
        // `struct sigaction`: the handler, an `int` of flags and the mask, in 32 bytes.
        var change: SignalAction? = nil
        if new.rawValue != 0 {
            var words = InlineArray<4, UInt64>(repeating: 0)
            try or { () throws(Errno) in
                try copyIn(&words, count: 32, from: new.rawValue, of: caller, &context)
            }
            let mask = SignalSet(low: words[1] >> 32 | words[2] << 32, high: words[2] >> 32 | words[3] << 32)
            change = SignalAction(
                handler: words[0], flags: SignalFlags(rawValue: UInt32(truncatingIfNeeded: words[1])), mask: mask)
        }
        guard let signal = Signal(number) else { throw .errno(.EINVAL) }
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in
                let was = try thread.signalAction(signal, change: change, &context)
                if old.rawValue != 0 {
                    var words = InlineArray<4, UInt64>(repeating: 0)
                    words[0] = was.handler
                    words[1] = UInt64(was.flags.rawValue) | was.mask.low << 32
                    words[2] = was.mask.low >> 32 | was.mask.high << 32
                    words[3] = was.mask.high >> 32
                    try copyOut(words, to: old.rawValue, of: caller, &context)
                }
            }
        }
    }
}

extension Sigprocmask: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in
                let set: SignalSet? = new.rawValue == 0 ? nil : try readSet(new, of: caller, &context)
                let was = try thread.signalMask(how: how, set, &context)
                if old.rawValue != 0 { try write(was, to: old, of: caller, &context) }
            }
        }
        return .value(0)
    }
}

extension Sigpending: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in
                try write(thread.pendingSignals(&context), to: set, of: caller, &context)
            }
        }
        return .value(0)
    }
}

extension Sigsuspend: SystemCall {
    /// Who delivers the signal makes it `EINTR`; a stop begins the wait again.
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let set = try or { () throws(Errno) in try readSet(mask, of: caller, &context) }
        try withThread { (thread) throws(Failure) in try thread.suspendForSignal(set, &context) }
        return .value(0)
    }
}

extension Sigaltstack: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let (new, old) = (self.new, self.old)
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in try change(new, old, thread, caller, &context) }
        }
        return .value(0)
    }

    /// `stack_t`: the address, the size and an `int` of flags, in 24 bytes.
    @inline(never) private borrowing func change(
        _ new: UserInput, _ old: UserOutput, _ thread: borrowing ProgramThread, _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Errno) {
        var words = InlineArray<3, UInt64>(repeating: 0)
        var wanted: (address: UInt64, size: UInt64, flags: Int32)? = nil
        if new.rawValue != 0 {
            try copyIn(&words, count: 24, from: new.rawValue, of: caller, &context)
            wanted = (words[0], words[1], Int32(truncatingIfNeeded: words[2]))
        }
        let stackPointer = withUserFrame { $0.stackPointer }
        let was = try thread.alternateStack(
            change: wanted, at: stackPointer, minimum: minimumSignalStack, &context)
        if old.rawValue != 0 {
            words[0] = was.address
            words[1] = was.size
            words[2] = UInt64(UInt32(bitPattern: was.flags))
            try copyOut(words, to: old.rawValue, of: caller, &context)
        }
    }
}

extension Sigreturn: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        _ = try programs.value.withCurrent { (thread) throws(Failure) in
            try or { () throws(Errno) in try signalReturn(thread, &caller, at: self.context, &context) }
        }
        return .registersAreSet
    }
}

/// The wait of the three calls: a signal of `set`.
@inline(never) private func wait(
    for set: SignalSet, deadline: UInt64?, isTimeValid: Bool, _ context: inout Sleepable,
    _ found: inout SignalInfo?
) throws(Failure) {
    try withThread { (thread) throws(Failure) in
        try or { () throws(Errno) in
            found = try thread.waitForSignal(set, deadline: deadline, isTimeValid: isTimeValid, &context)
        }
    }
}

extension Sigwait: SystemCall {
    /// Its errors are its result: the call itself succeeds.
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        do throws(Failure) {
            let wanted = try or { () throws(Errno) in try readSet(set, of: caller, &context) }
            var found: SignalInfo? = nil
            try wait(for: wanted, deadline: nil, isTimeValid: true, &context, &found)
            try or { () throws(Errno) in
                try copyOut(UInt32(bitPattern: found!.signal.rawValue), to: number, of: caller, &context)
            }
        } catch {
            guard case .errno(let errno) = error else { throw error }
            return .value(UInt(errno.rawValue))
        }
        return .value(0)
    }
}

extension Sigwaitinfo: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let wanted = try or { () throws(Errno) in try readSet(set, of: caller, &context) }
        var found: SignalInfo? = nil
        try wait(for: wanted, deadline: nil, isTimeValid: true, &context, &found)
        if info.rawValue != 0 {
            try or { () throws(Errno) in try write(found!, to: info, of: caller, &context) }
        }
        return .value(UInt(found!.signal.rawValue))
    }
}

extension Sigtimedwait: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        var at: UInt64? = nil
        var isTimeValid = true
        if timeout.rawValue != 0 {
            let length = try or { () throws(Errno) in try readTime(timeout.rawValue, of: caller, &context) }
            if let length { at = deadline(after: length) } else { isTimeValid = false }
        }
        let wanted = try or { () throws(Errno) in try readSet(set, of: caller, &context) }
        var found: SignalInfo? = nil
        try wait(for: wanted, deadline: at, isTimeValid: isTimeValid, &context, &found)
        if info.rawValue != 0 {
            try or { () throws(Errno) in try write(found!, to: info, of: caller, &context) }
        }
        return .value(UInt(found!.signal.rawValue))
    }
}

extension Sigfastblock: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        _ = try programs.value.withCurrent { (thread) throws(Failure) in
            try or { () throws(Errno) in
                switch command {
                case 1: try thread.setFastBlock(word, &context)
                case 2: try thread.unblockFastBlock(&caller, &context)
                default: try thread.unsetFastBlock(&caller, &context)
                }
            }
        }
        return .value(0)
    }
}
