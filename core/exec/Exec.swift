// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What the parts of `threads` ask of each other. Each is written once, for any world, so
// the checker runs it too.

/// Why a CPU looks for another thread.
public enum SwitchReason: Sendable { case preempted, yield, block, exit }

/// The operations on threads, in one world.
public struct Exec<W: ExecWorld> {
    public let world: W
    @inline(__always) public init(_ world: W) { self.world = world }
}

/// The lock of every change of a priority, and of who waits for which lock that sleeps.
public struct Lending<W: ExecWorld>: ~Copyable {
    public let lock: W.Lock
    public init(_ world: W) { lock = world.makeLock("lending", .lending) }
}
