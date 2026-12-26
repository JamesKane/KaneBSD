// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Arch
import Core
import KernelFoundation
import Processes

// Threads and the plain wait and wake (sys/kern/kern_thr.c, kern_umtx.c).

/// Gives the running thread to `body`.
func withThread(_ body: (borrowing ProgramThread) throws(Failure) -> Void) throws(Failure) {
    _ = try programs.value.withCurrent { (thread) throws(Failure) in try body(thread) }
}

/// Fills `words` with the first `count` bytes at `from`, and leaves the rest. `EFAULT`.
func copyIn<let size: Int>(
    _ words: inout InlineArray<size, UInt64>, count: Int, from: UInt, of caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Errno) {
    var span = words.mutableSpan
    var bytes = span.mutableBytes
    try caller.space.object.copyIn(try UserRange(from, count: count), into: &bytes, &context)
}

/// Writes `words` into the program's memory. `EFAULT`.
func copyOut<let size: Int>(
    _ words: InlineArray<size, UInt64>, to: UInt, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    try caller.space.object.copyOut(words.span.bytes, to: try UserRange(to, count: size * 8), &context)
}

/// A time on the platform's clock that is `length` nanoseconds from now.
func deadline(after length: UInt64) -> UInt64 {
    let frequency = platform.value.frequency
    let (seconds, rest) = (length / 1_000_000_000, length % 1_000_000_000)
    let (whole, overflow) = seconds.multipliedReportingOverflow(by: frequency)
    let ticks = whole &+ rest * frequency / 1_000_000_000 &+ 1
    let (at, more) = platform.value.now().addingReportingOverflow(ticks)
    return overflow || more ? UInt64.max : at
}

/// A program's `timespec`, as nanoseconds. Nil for one that is not a time. `EFAULT`.
func readTime(_ from: UInt, of caller: borrowing Caller, _ context: inout Sleepable) throws(Errno) -> UInt64? {
    var time = InlineArray<2, UInt64>(repeating: 0)
    try copyIn(&time, count: 16, from: from, of: caller, &context)
    return nanoseconds(seconds: Int64(bitPattern: time[0]), nanoseconds: Int64(bitPattern: time[1]))
}

/// The registers that a new thread begins with: stock's `cpu_set_upcall`.
@inline(never) private func startFrame(
    function: UInt64, argument: UInt64, stack: UInt64, size: UInt64, base: UInt64,
    _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) -> UserFrame {
    var frame = withUserFrame { $0.copy() }
    var all = frame.all
    #if arch(x86_64)
    let top = ((stack &+ size) & ~15) &- 8
    // The return address of the thread's first function: none. Stock does not look whether
    // it could be stored.
    do throws(Errno) {
        try caller.space.object.copyOut(
            InlineArray<1, UInt64>(repeating: 0).span.bytes, to: try UserRange(UInt(top), count: 8), &context)
    } catch {}
    all.rbp = 0
    all.rsp = top
    all.rdi = argument
    all.rip = function
    #elseif arch(arm64)
    all.sp = (stack &+ size) & ~15
    all.elr = function
    all.x.0 = argument
    all.x.29 = 0
    all.lr = 0
    #elseif arch(riscv64)
    all.sp = (stack &+ size) & ~15
    all.sepc = function
    all.a.0 = argument
    // `TP_OFFSET`: the program's thread block is before its own data.
    all.tp = base &+ 16
    #endif
    try frame.setRegisters(all)
    return frame
}

extension ThrNew: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try make(parameters, count, caller, &context)
        return .value(0)
    }

    @inline(never) private borrowing func make(
        _ parameters: UserInput, _ count: Int, _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Failure) {
        // `struct thr_param`: start_func, arg, stack_base, stack_size, tls_base, tls_size,
        // child_tid, parent_tid, flags, rtp.
        var p = InlineArray<13, UInt64>(repeating: 0)
        try or { () throws(Errno) in
            try copyIn(&p, count: count, from: parameters.rawValue, of: caller, &context)
            // `THR_SUSPENDED`, `THR_SYSTEM_SCOPE` and `THR_C_RUNTIME`.
            if UInt32(truncatingIfNeeded: p[8]) & ~7 != 0 { throw .EINVAL }
            if p[9] != 0 {
                let priority = try caller.space.object.read(
                    UInt32.self, UserInput(truncatingIfNeeded: UInt(p[9])), &context)
                // Only `RTP_PRIO_NORMAL`: the others are the scheduler's to come.
                if priority & 0xffff != 3 { throw .EINVAL }
            }
            // Stock's `cpu_set_user_tls`.
            if p[4] >= UInt64(UserRange.end) { throw .EINVAL }
        }
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in
                let frame = try startFrame(
                    function: p[0], argument: p[1], stack: p[2], size: p[3], base: p[4], caller, &context)
                #if arch(riscv64)
                let threadPointer: UInt64? = nil
                #else
                let threadPointer: UInt64? = p[4]
                #endif
                let child = p[6], parent = p[7]
                try thread.createThread(frame, threadPointer: threadPointer, &context) {
                    (number, context) throws(Errno) in
                    let one = InlineArray<1, Int>(repeating: Int(number))
                    var index = 0
                    while index < 2 {
                        let at = index == 0 ? child : parent
                        index += 1
                        if at == 0 { continue }
                        do throws(Errno) {
                            try caller.space.object.copyOut(
                                one.span.bytes, to: try UserRange(UInt(at), count: 8), &context)
                        } catch {
                            throw .EFAULT
                        }
                    }
                }
            }
        }
    }
}

extension ThrSetName: SystemCall {
    /// The name is looked at, and not kept: nothing reads a thread's name yet.
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            if name.rawValue != 0 {
                var bytes = InlineArray<20, UInt8>(repeating: 0)
                var span = bytes.mutableSpan
                var raw = span.mutableBytes
                do throws(Errno) {
                    _ = try caller.space.object.copyInString(name, into: &raw, &context)
                } catch {
                    if error != .ENAMETOOLONG { throw error }
                }
            }
        }
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in try thread.signalThread(self.thread, of: nil, 0, &context) }
        }
        return .value(0)
    }
}

extension ThrSuspend: SystemCall {
    /// Only without a time: the service turns the other into `EINTR`.
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        var at: UInt64? = nil
        var isZero = false
        if timeout.rawValue != 0 {
            let length = try or { () throws(Errno) in try readTime(timeout.rawValue, of: caller, &context) }
            guard let length else { throw .errno(.EINVAL) }
            isZero = length == 0
            at = deadline(after: length)
        }
        try withThread { (thread) throws(Failure) in
            try thread.suspendThread(deadline: at, isZero: isZero, &context)
        }
        return .value(0)
    }
}

extension ThrWake: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try withThread { (thread) throws(Failure) in
            try or { () throws(Errno) in try thread.wakeThread(self.thread, &context) }
        }
        return .value(0)
    }
}

/// The wait of `_umtx_op` on the word at `object`. `uaddr2` is a `timespec`, or with a
/// larger `size` a `struct _umtx_time`.
@inline(never) private func wait(
    _ call: borrowing UmtxOp, isShort: Bool, isPrivate: Bool, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) {
    var at: UInt64? = nil
    let (timeout, size) = (call.timeout, call.size)
    if timeout != 0 {
        var time = InlineArray<3, UInt64>(repeating: 0)
        let count = size <= 16 ? 16 : 24
        try or { () throws(Errno) in
            try copyIn(&time, count: count, from: timeout, of: caller, &context)
        }
        guard let length = nanoseconds(seconds: Int64(bitPattern: time[0]), nanoseconds: Int64(bitPattern: time[1]))
        else { throw .errno(.EINVAL) }
        // `UMTX_ABSTIME` asks for a clock that there is not yet.
        if UInt32(truncatingIfNeeded: time[2]) & 1 != 0 { throw .errno(.EOPNOTSUPP) }
        at = deadline(after: length)
    }
    let value = call.value
    let address = call.object
    // Kept until the wait is over, so that the key means this object and no later one.
    var shared: Use<MemoryObject>? = nil
    defer { _ = shared.take() }
    let key = try or { () throws(Errno) in
        try caller.umtxKey(UInt64(address), isPrivate: isPrivate, &shared, &context)
    }
    let word = UserInput(truncatingIfNeeded: address)
    do throws(Failure) {
        try waitOnWord(key, deadline: at, &context) { (context) throws(Errno) -> Bool in
            if isShort {
                return try caller.space.object.fetch(UInt32.self, word, &context) == UInt32(truncatingIfNeeded: value)
            }
            return try caller.space.object.fetch(UInt64.self, word, &context) == UInt64(value)
        }
    } catch {
        // Stock never begins it again.
        if case .interrupted = error { throw .errno(.EINTR) }
        throw error
    }
}

/// `UMTX_OP_NWAKE_PRIVATE`: all who wait privately on each word of a list.
@inline(never) private func wakeMany(
    _ list: UInt, count: UInt, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    var left = count
    var at = list
    while left > 0 {
        let address = try caller.space.object.read(UInt64.self, UserInput(truncatingIfNeeded: at), &context)
        var none: Use<MemoryObject>? = nil
        let key = try caller.umtxKey(address, isPrivate: true, &none, &context)
        wakeWord(key, count: Int32.max, &context)
        at &+= 8
        left -= 1
    }
}

extension UmtxOp: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        switch operation {
        case .wait(let isShort, let isPrivate):
            try wait(self, isShort: isShort, isPrivate: isPrivate, caller, &context)
        case .wake(let isPrivate):
            let count = Int32(truncatingIfNeeded: value)
            var shared: Use<MemoryObject>? = nil
            let key = try or { () throws(Errno) in
                try caller.umtxKey(UInt64(object), isPrivate: isPrivate, &shared, &context)
            }
            wakeWord(key, count: count, &context)
        case .wakeMany:
            try or { () throws(Errno) in try wakeMany(object, count: value, caller, &context) }
        case .notBuilt:
            throw .errno(.EOPNOTSUPP)
        }
        return .value(0)
    }
}
