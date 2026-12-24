// SPDX-License-Identifier: BSD-2-Clause

/// The order in which spin locks are taken: only one of a higher rank than all that are held
/// (docs/lld/threads.md, Lock order). A debug build checks each lock that is taken.
public enum LockRank: UInt8, Sendable {
    /// The addresses of the dynamic region.
    case kernelAddresses = 10
    case kernelPageTables = 20
    /// Any object's own lock, also one with a wait list.
    case object = 30
    /// From here on nothing may be allocated, freed, or dropped as the last reference.
    case zone = 40
    case magazineZone = 45
    case frames = 50
    case lending = 60
    case timers = 70
    case runQueue = 80
    case threadList = 90
    case console = 100
}
