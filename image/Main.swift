// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC

/// Where every port's entry code arrives, on a stack and with interrupts off.
@c @implementation
public func kernel_main(_ metadata: UInt64, _ kernelEnd: UInt64, _ runningAt: UInt64, _ linkedAt: UInt64) -> Never {
    let handoff = Handoff(metadata: metadata, kernelEnd: kernelEnd, runningAt: runningAt, linkedAt: linkedAt)
    var console = EarlyConsole()
    console.write("KaneBSD: hello from Swift\n")
    handoff.report(to: &console)
    // Sound: these are the addresses the loader passed, and its memory is still as it was.
    unsafe LoaderMetadata(of: handoff).report(to: &console)
    console.write(paddingIsClean() ? "  padding    clean\n" : "  padding    HOLDS OLD BYTES\n")
    console.write("KaneBSD: halted\n")
    while true { cpu_wait() }
}
