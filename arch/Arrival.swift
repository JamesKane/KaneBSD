// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// Where a started CPU gets to Swift, on every architecture (docs/lld/kernel-layout.md,
// Starting a CPU).

/// What the last CPU that arrived saw of itself.
public struct Arrival: Sendable {
    /// Its number, read as `percpu_id` does.
    public let id: UInt32
    /// Its area, as the start block gave it.
    public let area: UInt64
    /// An address on its stack.
    public let stack: UInt64
}

private let arrivals = Atomic<UInt32>(0)
private let arrivedId = Atomic<UInt32>(0)
private let arrivedArea = Atomic<UInt64>(0)
private let arrivedStack = Atomic<UInt64>(0)

/// How many CPUs have arrived.
public func arrivedCpus() -> UInt32 {
    // Acquiring: pairs with `secondary_main`.
    arrivals.load(ordering: .acquiring)
}

/// Only once `arrivedCpus` has counted it, and before the next is asked to start.
public func lastArrival() -> Arrival {
    // Relaxed: the caller's load of the count orders these.
    Arrival(id: arrivedId.load(ordering: .relaxed), area: arrivedArea.load(ordering: .relaxed),
            stack: arrivedStack.load(ordering: .relaxed))
}

/// Where a started CPU goes on, on its stack, with its area and with interrupts masked. It
/// says that it came, and halts: there are no threads yet.
@c @implementation
public func secondary_main(_ area: UnsafeMutablePointer<percpu>) -> Never {
    arrivedId.store(percpu_id(), ordering: .relaxed)
    arrivedArea.store(UInt64(UInt(bitPattern: area)), ordering: .relaxed)
    arrivedStack.store(processor_frame(), ordering: .relaxed)
    // Releasing: whoever sees the count sees the three above.
    arrivals.wrappingAdd(1, ordering: .releasing)
    while true { cpu_wait() }
}
