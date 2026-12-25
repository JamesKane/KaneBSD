// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation

/// Why a page fault of a program is not made good (docs/lld/address-spaces.md, A fault). The
/// layer above makes a signal of it with stock's code for that ISA, or `EFAULT` for a copy.
public enum FaultRefusal: Equatable, Sendable {
    /// Nothing is mapped there, or a guard is.
    case notMapped
    /// The entry does not allow it.
    case forbidden
    /// Past the end of the file, or the file has gone.
    case noPage
    /// The page could not be read.
    case failed
}

/// Makes the access that the running thread's program tried work, or a copy's for it. Nil when
/// it is to be tried again. The thread holds nothing that a fault may need.
///
/// No program has any memory yet, so every fault is refused.
public func resolveFault(_ fault: PageFault, _ context: inout Sleepable) -> FaultRefusal? { .notMapped }
