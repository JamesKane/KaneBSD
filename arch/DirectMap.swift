// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

/// The physical address that the direct map's first byte shows. Found once, at boot, and
/// the same ever after (docs/lld/kernel-layout.md, The address map).
private let base = Atomic<UInt64>(.max)

/// Before the final table is in use, by the one CPU that runs. `physical` is a
/// multiple of 1 GiB, so that the largest pages fit.
public func setDirectMapBase(_ physical: Address<Physical>) {
    precondition(physical.rawValue & (1 << 30 - 1) == 0)
    // Relaxed: one CPU runs, and the others see it with their first look at memory.
    let (isFirst, _) = base.compareExchange(expected: .max, desired: physical.rawValue, ordering: .relaxed)
    precondition(isFirst)
}

/// Not before `setDirectMapBase`.
public var directMapBase: Address<Physical> {
    let physical = base.load(ordering: .relaxed)
    precondition(physical != .max)
    return Address(physical)
}

/// Where the direct map shows this address. Only RAM is there.
public func directMapped(_ physical: Address<Physical>) -> Address<KernelVirtual> {
    let offset = physical.rawValue - directMapBase.rawValue
    precondition(offset < AddressMap.kernel.direct.size)
    return Address(AddressMap.kernel.direct.start + offset)
}
