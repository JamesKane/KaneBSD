// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import KernelLinked
import Machine
import Processes
import Terminal
import Vfs

/// Where every port's entry code arrives, on a stack and with interrupts off.
@c @implementation
public func kernel_main(_ metadata: UInt64, _ kernelEnd: UInt64, _ imagePhysical: UInt64) -> Never {
    startClock()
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
    var dumpArea: (start: Address<Physical>, size: UInt64) = (Address(0), 0)
    let ram = startMemory(handoff, loader, &dumpArea)
    // The loader's mappings are gone, so its list is read through the direct map.
    // Sound: RAM, which the direct map has, and which nothing has given out.
    let listed = unsafe LoaderMetadata(of: handoff, imageAt: directMapped(handoff.imagePhysical).rawValue)
    startDumpAndDebugger(listed, dumpArea)
    testMemory(ram, listed, &context)
    testArch(listed)
    testKernelSpace(handoff.imagePhysical, &context)
    // SMEP, SMAP or PAN from here on.
    withInterruptsMasked { _ in startUserSupportHere() }
    testUserTables(&context)
    testPlatform(listed)
    do throws(Errno) {
        try startTimers()
    } catch {
        panic("no memory for the timers")
    }
    testTimers(&context)
    // Interrupts are on from here on.
    do throws(Errno) { try startThreads(&context) } catch { panic("no threads: error \(error.rawValue)") }
    do throws(Errno) { try startEnder(&context) } catch { panic("no ender: error \(error.rawValue)") }
    do throws(Errno) { try startMemoryObjects() } catch { panic("no memory objects: error \(error.rawValue)") }
    do throws(Errno) { try startAddressSpaces() } catch { panic("no address spaces: error \(error.rawValue)") }
    do throws(Errno) { try startMounts(&context) } catch { panic("no mounts: error \(error.rawValue)") }
    do throws(Errno) { try startProcessTree() } catch { panic("no tree of processes: error \(error.rawValue)") }
    if let seed = listed.number(of: "debug.kane.preempt_seed"), seed != 0 {
        log("  random preemption, seed \(seed)")
        setPreemptSeed(seed)
    }
    startAndTestCpus(listed, &context)
    panicForTest(listed, &context)
    testCpus(&context)
    testTimersOnEachCpu(&context)
    testSmpMemory(&context)
    testThreads(listed, &context)
    testLocks(listed, &context)
    testUsesAndOwners(&context)
    testFiles(&context)
    testVnodes(&context)
    testWalk(&context)
    testOpenFileLayer(seed: listed.number(of: "debug.kane.preempt_seed") ?? 0, &context)
    testMemoryObjects(&context)
    testAddressSpaces(&context)
    testFaults(seed: listed.number(of: "debug.kane.preempt_seed") ?? 0, &context)
    startCalls(listed)
    testPrograms(listed, &context)
    startFreeBSDPrograms(listed, &context)
    testUserEntry(listed, &context)
    let rootMount = startRoot(listed, handoff, &context)
    testTmpFs(rootMount, listed, handoff, &context)
    let console = startDevices(rootMount, &context)
    testProcesses(&context)
    testSignals(seed: listed.number(of: "debug.kane.preempt_seed") ?? 1, &context)
    testTree(seed: listed.number(of: "debug.kane.preempt_seed") ?? 1, &context)
    testSignalDelivery(&context)
    testThreadsOfPrograms(listed, &context)
    testCalls(&context)
    testExecve(listed, rootMount, &context)
    testFork(&context)
    testDevices(console, &context)
    releaseRootArchive(listed, handoff)
    testSecurity()
    testMaps()
    log("KaneBSD: halted")
    // The others go on, and may ask this CPU for a shoot-down, so it sleeps rather than
    // stops.
    while true { sleepThread(until: platform.value.now() &+ platform.value.frequency, &context) }
}

/// docs/lld/kernel-memory.md, From boot to zones. Returns what is RAM, with what the boot
/// itself took as reserved.
@inline(never) private func startMemory(
    _ handoff: Handoff, _ loader: borrowing LoaderMetadata, _ dumpArea: inout (start: Address<Physical>, size: UInt64)
) -> MemoryRuns {
    #if arch(riscv64)
    // `publish` names harts by it. Sound: there is no other CPU yet.
    if let hart = loader.bootHart() { unsafe setHardwareId(of: 0, to: hart) }
    #endif
    guard var memory = readMemory(handoff, loader, &dumpArea) else { panic("the loader passed no memory map") }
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

private func readMemory(
    _ handoff: Handoff, _ loader: borrowing LoaderMetadata, _ dumpArea: inout (start: Address<Physical>, size: UInt64)
) -> BootMemory? {
    #if arch(x86_64)
    let lowLimit: UInt64 = 1 << 20
    #else
    let lowLimit: UInt64 = 0
    #endif
    let image = KernelImage.current.start
    guard let end = loader.end(handoff), end > image else { panic("the loader did not say where it stopped") }
    // The image, what a devicetree reserves, and the dump area.
    var exclusions = InlineArray<65, MemoryExclusion>(repeating: MemoryExclusion(start: Address(0), bytes: 0))
    exclusions[0] = MemoryExclusion(start: handoff.imagePhysical, bytes: end - image)
    var count = 1
    #if !arch(x86_64)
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
    // In MiB.
    let megabytes = loader.number(of: "debug.kane.dump_memory") ?? 0
    return loader.withEfiMap { map, stride in
        if megabytes > 0 {
            let bytes = min(megabytes, 1 << 20) << 20
            if let start = DumpWriter.chooseArea(map: map, stride: stride, excluding: exclusions.span.extracting(first: count),
                                                 lowLimit: lowLimit, directSize: AddressMap.kernel.direct.size, bytes: bytes) {
                exclusions[count] = MemoryExclusion(start: start, bytes: bytes)
                dumpArea = (start, bytes)
                log("  \(megabytes) MiB at \(start) are kept for a crash dump")
            } else {
                log("  there are no \(megabytes) MiB to keep for a crash dump")
            }
        }
        do throws(Errno) {
            // Sound: this is the one boot.
            return try BootMemory(map: map, stride: stride, excluding: exclusions.span, lowLimit: lowLimit,
                                  directSize: AddressMap.kernel.direct.size, into: unsafe MemoryRuns.ofBoot())
        } catch {
            panic("the memory map cannot be used: error \(error.rawValue)")
        }
    }
}

/// Where the dump can be written, and what a panic needs to know for it and for the
/// debugger (docs/lld/kernel-layout.md, The crash dump).
private func startDumpAndDebugger(_ loader: borrowing LoaderMetadata, _ area: (start: Address<Physical>, size: UInt64)) {
    configureDump(DumpSettings(area: area.start, size: area.size, buildId: linked_build_id()))
    if loader.isSet("debug.kane.debugger", to: "1") { enableDebuggerAfterPanic() }
}
