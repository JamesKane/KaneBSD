// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import Core
import KernelFoundation
import Machine

/// Where every port's entry code arrives, on a stack and with interrupts off.
@c @implementation
public func kernel_main(_ metadata: UInt64, _ kernelEnd: UInt64, _ imagePhysical: UInt64) -> Never {
    let handoff = Handoff(metadata: metadata, kernelEnd: kernelEnd, imagePhysical: imagePhysical)
    log("KaneBSD: hello from Swift")
    handoff.report()
    // Sound: these are the addresses the loader passed, and its memory is still as it was.
    let loader = unsafe LoaderMetadata(of: handoff)
    // This function never returns, so no check of it sees that the guard has changed.
    cpu_set_stack_guard(chooseStackGuard(loader))
    loader.report()
    log("  test padding: \(paddingIsClean() ? "passed" : "FAILED")")
    // Sound: this is where the first thread begins.
    var context = unsafe Sleepable()
    testFoundation(&context)
    testConsole()
    let ram = startMemory(handoff, loader)
    // The loader's mappings are gone, so its list is read through the direct map.
    // Sound: RAM, which the direct map has, and which nothing has given out.
    let listed = unsafe LoaderMetadata(of: handoff, imageAt: directMapped(handoff.imagePhysical).rawValue)
    testMemory(ram, listed, &context)
    testArch(listed)
    testKernelSpace(handoff.imagePhysical, &context)
    testPlatform(listed)
    panicForTest(listed)
    log("KaneBSD: halted")
    while true { cpu_wait() }
}

/// docs/lld/kernel-memory.md, From boot to zones. Returns what is RAM, with what the boot
/// itself took as reserved.
@inline(never) private func startMemory(_ handoff: Handoff, _ loader: borrowing LoaderMetadata) -> MemoryRuns {
    #if arch(riscv64)
    // `publish` names harts by it. Sound: there is no other CPU yet.
    if let hart = loader.bootHart() { unsafe setHardwareId(of: 0, to: hart) }
    #endif
    guard var memory = readMemory(handoff, loader) else { panic("the loader passed no memory map") }
    let startPages = memory.startPages
    let spare = KernelSpace.start(&memory.runs, imagePhysical: handoff.imagePhysical, startPages: startPages)
    log("  the final table is in use, \(spare.count) pages of the table pool are left")
    // Sound: `KernelSpace` has just mapped the direct map and the records of all runs, and
    // nothing has used either.
    unsafe startAllocator(memory.runs, base: directMapBase, records: AddressMap.kernel.frameRecords.start,
                          offset: AddressMap.kernel.direct.start &- directMapBase.rawValue)
    giveReservedFrames(from: spare.first, count: spare.count)
    log("  memory: \(frameCounts().total / 256) MiB in \(memory.runs.count) runs, from \(directMapBase)")
    if memory.bytesBeyond + memory.bytesLeftOut > 0 {
        log("  not used: \(memory.bytesBeyond >> 20) MiB out of reach, \(memory.bytesLeftOut >> 20) MiB in too many pieces")
    }
    return memory.runs
}

private func readMemory(_ handoff: Handoff, _ loader: borrowing LoaderMetadata) -> BootMemory? {
    #if arch(x86_64)
    let lowLimit: UInt64 = 1 << 20
    #else
    let lowLimit: UInt64 = 0
    #endif
    let image = KernelImage.current.start
    guard let end = loader.end(handoff), end > image else { panic("the loader did not say where it stopped") }
    // Not yet here: the dump area.
    var exclusions = InlineArray<64, MemoryExclusion>(repeating: MemoryExclusion(start: Address(0), bytes: 0))
    exclusions[0] = MemoryExclusion(start: handoff.imagePhysical, bytes: end - image)
    #if !arch(x86_64)
    var count = 1
    do throws(Errno) {
        try DeviceTree.reservedMemory(in: loader.deviceTree()) { range, isUnmapped in
            if count == 64 { panic("the devicetree reserves more than 63 ranges") }
            exclusions[count] = MemoryExclusion(start: range.base, bytes: range.size, isRam: !isUnmapped)
            count += 1
        }
        log("  the devicetree reserves \(count - 1) ranges")
    } catch {
        // There is none, or it is damaged: then the machine graph says so.
    }
    #endif
    return loader.withEfiMap { map, stride in
        do throws(Errno) {
            // Sound: this is the one boot.
            return try BootMemory(map: map, stride: stride, excluding: exclusions.span, lowLimit: lowLimit,
                                  directSize: AddressMap.kernel.direct.size, into: unsafe MemoryRuns.ofBoot())
        } catch {
            panic("the memory map cannot be used: error \(error.rawValue)")
        }
    }
}
