// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Signals

// What a call answers, and what that makes of the frame (docs/lld/syscall-path.md, A call is
// a type, and Waiting, signals and restarts). Nothing here touches a frame.

/// What a call that did not fail says.
public enum Reply: Equatable {
    case value(UInt)
    /// A second result too. With `value`, amd64 leaves %rdx as it was, and the others give 0.
    case pair(UInt, UInt)
    /// The call has written the frame itself: stock's `EJUSTRETURN`.
    case registersAreSet
    /// `_exit`.
    case processEnds(ExitStatus)
    /// `thr_exit`.
    case threadEnds
}

/// What is to be done to the frame.
public enum FrameWrite: Equatable {
    case result(UInt, UInt?)
    case error(Errno)
    /// The call runs again, and its registers stay.
    case restart
    case nothing

    public init(_ reply: Reply) {
        switch reply {
        case .value(let value): self = .result(value, nil)
        case .pair(let first, let second): self = .result(first, second)
        case .registersAreSet: self = .nothing
        // The frame of the last thread's `thr_exit` returns 0, and a process that ends never
        // looks.
        case .processEnds, .threadEnds: self = .result(0, nil)
        }
    }
}

/// A failure as the program sees it: what the frame gets, and the signal that goes with it.
public struct Refused: Equatable {
    public let write: FrameWrite
    public let signal: Signal?

    /// `restarts`: whether this call ever begins again.
    public init(_ failure: Failure, restarts: Bool) {
        switch failure {
        case .errno(let errno): (write, signal) = (.error(errno), nil)
        case .interrupted(let restart): (write, signal) = (restart && restarts ? .restart : .error(.EINTR), nil)
        case .overFileLimit: (write, signal) = (.error(.EFBIG), .fileSize)
        }
    }
}

/// A service throws `Errno`, and `perform` throws `Failure`: Swift does not turn one into the
/// other by itself.
@inline(__always)
public func or<T: ~Copyable>(_ body: () throws(Errno) -> T) throws(Failure) -> T {
    do throws(Errno) { return try body() } catch { throw .errno(error) }
}
