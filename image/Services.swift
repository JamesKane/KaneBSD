// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation

// Calls up from the foundation. `core` answers those of a panic, and takes over the others
// with the scheduler (docs/lld/threads.md, What this adds elsewhere).

@c @implementation
public func interrupts_on_again() {
    if threadsAreRunning() { Exec(KernelWorld()).preemptIfAsked() }
}

/// For each CPU, two words: bit n of the first says that it holds a lock of rank 5n, and
/// the second how many of the run queues' rank. A CPU's words are used by it only, with
/// interrupts masked.
// Sound: as above.
nonisolated(unsafe) private var heldRanks = InlineArray<512, UInt64>(repeating: 0)

/// Only debug builds call it (docs/lld/threads.md, Lock order).
@c @implementation
public func lock_check(_ rank: UInt8, _ taken: Bool) {
    // What runs after a panic has begun is not to be stopped by it.
    if hasPanicked() { return }
    let cpu = Int(cpuHint())
    let bit: UInt64 = 1 << UInt64(rank / 5)
    let isRunQueue = rank == LockRank.runQueue.rawValue
    let held = heldRanks[2 * cpu]
    let runQueues = heldRanks[2 * cpu + 1]
    if !taken {
        if isRunQueue {
            heldRanks[2 * cpu + 1] = runQueues &- 1
            if runQueues > 1 { return }
        }
        heldRanks[2 * cpu] = held & ~bit
        return
    }
    // Above all that are held, or the second of two run queues.
    if held >= bit && !(isRunQueue && held < bit << 1 && runQueues == 1) {
        let highest = UInt8(truncatingIfNeeded: (63 - held.leadingZeroBitCount) * 5)
        panic("lock order: a lock of rank \(rank) is taken while one of rank \(highest) is held")
    }
    heldRanks[2 * cpu] = held | bit
    if isRunQueue { heldRanks[2 * cpu + 1] = runQueues &+ 1 }
}

@c @implementation
public func cpu_arrived() -> Never { runArrivedCpu() }

@c @implementation
public func panic_begins() -> Bool { beginPanic() }

@c @implementation
public func panic_reported() { panicReported() }
