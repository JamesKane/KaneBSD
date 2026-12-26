// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Arch
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Vfs

// Steps 4 to 9 of a system call, from the words in the frame to the result in the frame
// (docs/lld/syscall-path.md, The steps). Step 3, which lends the `Caller`, is L5's.

/// What became of a call: what its thread is to do, and what the frame got.
struct Done {
    var ending: CallEnding
    var write: FrameWrite
}

/// Step 4, and what of a call is refused before it is looked at.
private struct Fetched {
    var entry: CallEntry
    var call: Syscall?
    var refusal: Errno?
}

/// `ProgramFormat.systemCall` of the contract `.freebsd`.
public func systemCall(_ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable) -> CallEnding {
    var fetched = Fetched(entry: entryOfFrame(), call: nil, refusal: nil)
    fetch(&fetched, caller, &context)
    let number = fetched.entry.number
    var done = Done(ending: .none, write: .nothing)
    if let refusal = fetched.refusal {
        done = answer(.error(refusal))
    } else {
        perform(fetched.call, fetched.entry.words, &caller, &context, &done)
    }
    if isTraced(caller) { resultHook(caller, number, done.write) }
    return done.ending
}

@inline(never) private func entryOfFrame() -> CallEntry {
    withUserFrame { frame in
        CallEntry(.native, register: frame.callNumber) { frame.argument($0) }
    }
}

/// Steps 4 to 6.
@inline(never) private func fetch(_ fetched: inout Fetched, _ caller: borrowing Caller, _ context: inout Sleepable) {
    let number = fetched.entry.number
    let call = number < Syscall.tableSize ? Syscall(rawValue: UInt16(truncatingIfNeeded: number)) : nil
    fetched.call = call
    // Before all else, as stock: a bad stack pointer is found before capability mode.
    let onStack = fetched.entry.wordsOnStack(of: call?.argumentCount ?? 0, .native)
    if onStack != 0 {
        do throws(Errno) {
            try readStack(&fetched.entry, onStack, caller, &context)
        } catch {
            fetched.refusal = error
        }
    }
    if isTraced(caller) { rawHook(caller, number, fetched.entry.words) }
    // The one place where capability mode refuses a call.
    if fetched.refusal == nil && caller.file.credential.object.isInCapabilityMode && !isAllowedInCapabilityMode(number, call) {
        fetched.refusal = .ECAPMODE
    }
}

/// amd64's words after the sixth: they are above the return address on the program's stack.
@inline(never) private func readStack(
    _ entry: inout CallEntry, _ count: Int, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let stack = UInt(truncatingIfNeeded: withUserFrame { $0.stackPointer })
    for index in 0..<count {
        let at = UserInput(truncatingIfNeeded: stack &+ UInt(8 * (index + 1)))
        entry.words[entry.held + index] = try caller.space.object.read(UInt.self, at, &context)
    }
}

/// Stock's `SYF_CAPENABLED`. A number past the table passes, and gets `ENOSYS`. One inside it
/// that we have no name for is refused, as stock refuses the numbers that it has no call for.
private func isAllowedInCapabilityMode(_ number: UInt32, _ call: Syscall?) -> Bool {
    guard let call else { return number >= Syscall.tableSize }
    return call.isAllowedInCapabilityMode
}

/// Step 7 for one type of call, and step 8. Each has a frame of its own, so that the locals of
/// one do not count against another.
@inline(never) func run<C: SystemCall>(
    _: C.Type, _ words: borrowing SyscallWords, _ caller: inout Caller, _ context: inout Sleepable,
    _ done: inout Done
) {
    do throws(Failure) {
        // Not by `or`: its closure could not have the borrowed words.
        let call: C
        do throws(Errno) { call = try C(words) } catch { throw .errno(error) }
        decodedHook(call)
        let reply = try call.perform(&caller, &context)
        done = answer(reply)
    } catch {
        done = refuse(error, restarts: C.restarts, caller, &context)
    }
}

/// Step 8 for a call that failed.
@inline(never) private func refuse(
    _ failure: Failure, restarts: Bool, _ caller: borrowing Caller, _ context: inout Sleepable
) -> Done {
    let refused = Refused(failure, restarts: restarts)
    if let signal = refused.signal { caller.raise(signal, &context) }
    return answer(refused.write)
}

/// Step 8 for one that did not.
@inline(never) private func answer(_ reply: Reply) -> Done {
    var done = answer(FrameWrite(reply))
    switch reply {
    case .processEnds(let status): done.ending = .process(status)
    case .threadEnds: done.ending = .thread
    case .value, .pair, .registersAreSet: break
    }
    return done
}

@inline(never) func answer(_ write: FrameWrite) -> Done {
    withUserFrame { frame in
        switch write {
        case .result(let first, let second):
            frame.setResult(UInt64(first), second.map { UInt64($0) })
        case .error(let errno): frame.setError(UInt64(errno.rawValue))
        case .restart: frame.restartSystemCall()
        case .nothing: break
        }
    }
    return Done(ending: .none, write: write)
}
