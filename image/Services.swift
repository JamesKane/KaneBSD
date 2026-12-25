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

/// What each CPU holds. A CPU's is used by it only, with interrupts masked.
// Sound: as above.
nonisolated(unsafe) private var heldRanks = InlineArray<256, HeldRanks>(repeating: HeldRanks())

/// Only debug builds call it (docs/lld/threads.md, Lock order).
@c @implementation
public func lock_check(_ rank: UInt8, _ taken: Bool) {
    // What runs after a panic has begun is not to be stopped by it.
    if hasPanicked() { return }
    let cpu = Int(cpuHint())
    if !taken {
        heldRanks[cpu].release(rank)
    } else if let highest = heldRanks[cpu].take(rank) {
        panic("lock order: a lock of rank \(rank) is taken while one of rank \(highest) is held")
    }
}

@c @implementation
public func cpu_arrived() -> Never { runArrivedCpu() }

@c @implementation
public func panic_begins() -> Bool { beginPanic() }

@c @implementation
public func panic_reported() { panicReported() }
