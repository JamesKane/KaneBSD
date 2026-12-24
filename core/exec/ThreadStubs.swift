// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Stand-ins for what the job "threads and scheduler" writes, for the timers' code and
// tests. To be dropped when the two are merged.

extension Exec {
    /// Without `makeReady`.
    func timeOut(_ thread: ThreadRef, _ spinning: inout Spinning) {
        _ = world[thread].wait.compareExchange(WaitState.waiting.rawValue, WaitState.timedOut.rawValue, .relaxed)
    }

    func endSlice(now: UInt64, _ context: inout InInterrupt) {
        let cpu = world.cpu(&context)
        world.withLock(world[cpu: cpu].queue.lock, &context) { _ in
            if world[cpu: cpu].queue.sliceEnd.load() <= now { world[cpu: cpu].needsReschedule.store(1, .relaxed) }
        }
    }
}
