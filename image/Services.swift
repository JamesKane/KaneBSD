// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core

// Calls up from the foundation. `core` answers those of a panic, and takes over the others
// with the scheduler (docs/lld/threads.md, What this adds elsewhere).

@c @implementation
public func interrupts_on_again() {}

@c @implementation
public func lock_check(_ rank: UInt8, _ taken: Bool) {}

@c @implementation
public func panic_begins() -> Bool { beginPanic() }

@c @implementation
public func panic_reported() { panicReported() }
