// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Processes
import SignalFrame
import Synchronization
import SystemCalls

// What a program of FreeBSD's is given, set once at boot: its format, the page that all
// share, and how much of it goes to random places.

private func ignoreRelease(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {}

/// After `startPrograms`, and before there is a program of FreeBSD's.
@inline(never) func startFreeBSDPrograms(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    do throws(Errno) {
        try seedRandom(loader.entropy() ?? 0, &context)
        try makeSharedPage(&context)
        try setExecveBounds(freebsdExecveBounds)
        try setProgramFormat(of: .freebsd, ProgramFormat(
            systemCall: systemCall, trapped: programTrapSignal, deliver: deliverSignal, released: ignoreRelease,
            start: startFreeBSDProgram))
    } catch {
        panic("no programs of FreeBSD's: error \(error.rawValue)")
    }
    // Stock's `kern.elf64.aslr`, as the loader may set it.
    var on = Randomisation.all.rawValue
    let switches: InlineArray<4, (StaticString, Randomisation)> = [
        ("kern.elf64.aslr.enable", .enable), ("kern.elf64.aslr.pie_enable", .positionIndependent),
        ("kern.elf64.aslr.stack", .stack), ("kern.elf64.aslr.shared_page", .sharedPage),
    ]
    for index in 0..<switches.count where loader.number(of: switches[index].0) == 0 {
        on &= ~switches[index].1.rawValue
    }
    // Relaxed: a switch.
    programRandomisation.store(on, ordering: .relaxed)
}
