// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes

// docs/lld/syscall-path.md, A call is a type.

/// A call: its words, decoded by `CallDecoding`, and what it then does.
protocol SystemCall: CallDecoding {
    /// Whether it may begin again after a signal. One that depends on its arguments says true,
    /// and turns the interruption into `EINTR` itself.
    static var restarts: Bool { get }
    /// Copies in, permission, the service, copies out.
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply
}

extension SystemCall {
    static var restarts: Bool { false }
}

/// Writes a `long` or an `int` into the program's memory, at any address, as stock's `copyout`.
/// `EFAULT`.
func copyOut(
    _ value: Int, to: UserOutput, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let one = InlineArray<1, Int>(repeating: value)
    try caller.space.object.copyOut(one.span.bytes, to: try UserRange(to.rawValue, count: 8), &context)
}

func copyOut(
    _ value: UInt32, to: UserOutput, of caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let one = InlineArray<1, UInt32>(repeating: value)
    try caller.space.object.copyOut(one.span.bytes, to: try UserRange(to.rawValue, count: 4), &context)
}
