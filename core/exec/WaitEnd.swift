// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// How a wait ends without what it waited for, and what a service throws then
// (docs/lld/syscall-path.md, Waiting, signals and restarts).

/// What may end a wait early, beside its deadline.
public enum EndsFor: Sendable {
    /// Nothing. So it is for locks, and for whoever could not go on without an answer.
    case never
    /// Only the end of the thread.
    case end
    /// Signals and stops too. Such a wait holds nothing that others wait for.
    case signals
}

public enum WaitEnd: Error, Equatable {
    case timedOut
    /// `restart`: the call may be made again, if it is one that ever is.
    case interrupted(restart: Bool)
}

/// What a service that may wait for long throws. The others throw an `Errno`.
public enum Failure: Error, Equatable {
    case errno(Errno)
    case interrupted(restart: Bool)
    /// `EFBIG`, and `SIGXFSZ` from the call: a file would pass the process's own limit.
    case overFileLimit
}
