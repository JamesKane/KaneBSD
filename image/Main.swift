// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import Core
import KernelFoundation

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
    startKernelSpace(handoff, loader)
    // The loader's mappings are gone, so its list is read through the direct map.
    // Sound: RAM, which the direct map has, and which nothing has given out.
    let listed = unsafe LoaderMetadata(of: handoff, imageAt: directMapped(handoff.imagePhysical).rawValue)
    testArch(listed)
    testKernelSpace(handoff.imagePhysical, &context)
    panicForTest(listed)
    log("KaneBSD: halted")
    while true { cpu_wait() }
}

/// Steps 1 to 3 of docs/lld/kernel-memory.md, From boot to zones.
@inline(never) private func startKernelSpace(_ handoff: Handoff, _ loader: borrowing LoaderMetadata) {
    #if arch(riscv64)
    // `publish` names harts by it. Sound: there is no other CPU yet.
    if let hart = loader.bootHart() { unsafe setHardwareId(of: 0, to: hart) }
    #endif
    // Sound: this is the one boot.
    var runs = unsafe MemoryRuns.ofBoot()
    let startPages = readTemporaryRuns(handoff, into: &runs)
    let spare = KernelSpace.start(&runs, imagePhysical: handoff.imagePhysical, startPages: startPages)
    log("  the final table is in use, \(spare.count) pages of the table pool are left")
    startTemporaryFrames(&runs, spare)
}
