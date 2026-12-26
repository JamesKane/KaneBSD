// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Signals
import Synchronization

// A call that is not there (docs/lld/syscall-path.md, What is not built yet).

/// How many of a number and a program are remembered, and so logged.
private var mostLogged: Int { 128 }

private struct Seen: BitwiseCopyable {
    var number: UInt32
    var program: InlineArray<20, UInt8>

    func isSame(as other: Seen) -> Bool {
        if number != other.number { return false }
        for index in 0..<20 where program[index] != other.program[index] { return false }
        return true
    }
}

/// Memory of its own: it is too large for the stack that would make it.
private let logged = Late<SpinLock<Table<Seen>>>()

/// `kern.signosys`: 0, and a number that is not there raises no signal.
private let signalsAtAll = Atomic<UInt64>(1)

public func setSignalsOnMissingCalls(_ isOn: Bool) {
    signalsAtAll.store(isOn ? 1 : 0, ordering: .relaxed)
}

/// Once, at boot. With `logsEveryCall`, each program that is made from now on has its calls
/// logged: the boot option `debug.kane.log_calls`.
public func startSystemCalls(logsEveryCall: Bool) throws(Errno) {
    try logged.start(SpinLock(try Table<Seen>(capacity: mostLogged)))
    if logsEveryCall { tracingOfNewProcesses.store(1, ordering: .relaxed) }
}

/// Stock's `kern_nosys`: `SIGSYS`, and `ENOSYS`.
@inline(never) func noSuchCall(_ caller: borrowing Caller, _ context: inout Sleepable) -> Done {
    if signalsAtAll.load(ordering: .relaxed) != 0 { caller.raise(.systemCall, &context) }
    return answer(.error(.ENOSYS))
}

/// A call of FreeBSD's that we have not built: as `noSuchCall`, and one line in the log for
/// each number and program.
@inline(never) func notBuilt(_ call: Syscall, _ caller: borrowing Caller, _ context: inout Sleepable) -> Done {
    note(call, caller, &context)
    return noSuchCall(caller, &context)
}

@inline(never) private func note(_ call: Syscall, _ caller: borrowing Caller, _ context: inout Sleepable) {
    if !logged.isStarted { return }
    let seen = Seen(number: UInt32(call.rawValue), program: caller.programName(&context))
    var isNew = false
    var isLast = false
    logged.value.withLock(&context) { logged, _ in
        for index in 0..<logged.count where logged[index].isSame(as: seen) { return }
        do throws(Errno) { try logged.append(seen) } catch { return }
        isNew = true
        isLast = logged.count == mostLogged
    }
    if !isNew { return }
    var length = 0
    while length < 20 && seen.program[length] != 0 { length += 1 }
    let name = seen.program.span.extracting(first: length)
    log("  system call not built: \(call.name) (\(seen.number)), called by \(name)")
    if isLast { log("  system call not built: no more of them are logged") }
}
