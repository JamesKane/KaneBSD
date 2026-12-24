// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import KernelFoundation

/// Where every port's entry code arrives, on a stack and with interrupts off.
@c @implementation
public func kernel_main(_ metadata: UInt64, _ kernelEnd: UInt64, _ runningAt: UInt64, _ linkedAt: UInt64) -> Never {
    let handoff = Handoff(metadata: metadata, kernelEnd: kernelEnd, runningAt: runningAt, linkedAt: linkedAt)
    Backtrace.codeRuns(at: runningAt, linkedAt: linkedAt)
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
    panicForTest(loader)
    log("KaneBSD: halted")
    while true { cpu_wait() }
}
