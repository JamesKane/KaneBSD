// SPDX-License-Identifier: BSD-2-Clause
import ArchC

/// The registers of a program while its thread is in the kernel. They are in the thread's
/// trap frame, and this is the only way to them for whoever is above this layer: what a
/// program may set is checked here (docs/lld/syscall-path.md, Waiting, signals and restarts).
///
/// It is the trap frame and nothing else, so that one can be lent as the other.
@frozen public struct UserFrame: ~Copyable {
    var registers: trap_frame
}
