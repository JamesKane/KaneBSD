// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Synchronization

// Calls up from the foundation that have nobody to answer them yet. `core` takes them over
// with the scheduler (docs/lld/threads.md, What this adds elsewhere).

@c @implementation
public func interrupts_on_again() {}

@c @implementation
public func lock_check(_ rank: UInt8, _ taken: Bool) {}

private let panics = Atomic<Bool>(false)

/// While there is one CPU, a second panic is one during the first.
@c @implementation
public func panic_begins() -> Bool { !panics.exchange(true, ordering: .relaxed) }

@c @implementation
public func panic_reported() {}
