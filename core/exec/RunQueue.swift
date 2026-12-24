// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// The threads that are ready to run on one CPU.
public struct RunQueue<W: ExecWorld>: ~Copyable {
    /// Guards the queue, the run-queue words of every thread in it, and the two below.
    public let lock: W.Lock
    /// The priority of what runs here, or `idlePriority`.
    public let runningPriority: W.Plain
    /// When the running thread's time is over. All ones: no end.
    public let sliceEnd: W.Plain
    /// How many are in it. Written under the lock, and read also without.
    public let count: W.Word

    /// Later than any thread's.
    public static var idlePriority: UInt64 { 256 }

    public init(_ world: W) {
        lock = world.makeLock("run queue", .runQueue)
        runningPriority = world.makePlain("running priority", Self.idlePriority)
        sliceEnd = world.makePlain("slice end", .max)
        count = world.makeWord("queue count", 0)
    }
}
