// SPDX-License-Identifier: BSD-2-Clause

/// The order in which spin locks are taken: only one of a higher rank than all that are held
/// (docs/lld/threads.md, Lock order). A debug build checks each lock that is taken. All are even.
public enum LockRank: UInt8, Sendable {
    /// The addresses of the dynamic region.
    case kernelAddresses = 10
    case kernelPageTables = 20
    /// Parents, children, groups, sessions and ids.
    case processTree = 24
    /// One process. Never two at once.
    case process = 26
    /// A mount's table of vnodes.
    case vnodeTable = 28
    /// Any object's own lock, also one with a wait list.
    case object = 30
    /// A memory object's pages. Two of a chain: the front first.
    case memoryObject = 32
    /// The page tables of one address space.
    case spaceTables = 34
    /// The lists of the mappings of frames.
    case mappingLists = 36
    /// What was dropped, and waits to be ended.
    case enders = 38
    /// From here on nothing may be allocated, freed, or dropped as the last reference.
    case zone = 40
    case magazineZone = 46
    case frames = 50
    case lending = 60
    case timers = 70
    case runQueue = 80
    case threadList = 90
    case console = 100
}
