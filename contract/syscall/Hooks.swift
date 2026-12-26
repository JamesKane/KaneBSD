// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Synchronization

// The three points where `ktrace`, `ptrace`, audit and DTrace will listen (docs/lld/
// syscall-path.md, Hooks for tracing). Each is one test of one word of the process. For now
// raw and result log, for the boot option.

@inline(__always) func isTraced(_ caller: borrowing Caller) -> Bool {
    caller.process.object.tracing.load(ordering: .relaxed) != 0
}

/// Number and words, before anything has looked at them. A debugger that changes them here
/// will have step 4 done again.
@inline(never) func rawHook(_ caller: borrowing Caller, _ number: UInt32, _ words: borrowing SyscallWords) {
    log("  call \(caller.process.object.id).\(caller.thread): \(number) (\(hex: words[0]), \(hex: words[1]), \(hex: words[2]), \(hex: words[3]))")
}

/// The call's type and value. Nobody listens here before `ktrace` and DTrace do.
@inline(__always) func decodedHook<C: SystemCall>(_ call: borrowing C) {}

/// After the frame has the result.
@inline(never) func resultHook(_ caller: borrowing Caller, _ number: UInt32, _ write: FrameWrite) {
    let id = caller.process.object.id
    switch write {
    case .result(let value, _): log("  call \(id).\(caller.thread): \(number) = \(hex: value)")
    case .error(let errno): log("  call \(id).\(caller.thread): \(number) failed, \(errno)")
    case .restart: log("  call \(id).\(caller.thread): \(number) begins again")
    case .nothing: log("  call \(id).\(caller.thread): \(number) has written its frame")
    }
}
