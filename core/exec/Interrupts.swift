// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import KernelFoundation

// What an interrupt does, once `Platform` knows which it is. Most bodies come with the
// scheduler.

/// Timers that are due, and then the time slice.
func timerInterrupt(_ context: inout InInterrupt) {
    let world = KernelWorld()
    // Before a CPU has its `CpuExec` there is no timer, and no slice.
    guard Int(cpuId(&context)) < world.cpuCount else { return }
    Exec(world).fireDue(now: world.now(), &context)
}

func interCpuInterrupt(_ kinds: InterCpuSet, _ context: inout InInterrupt) {
    if kinds.contains(.shootDown) { answerShootDowns(&context) }
    let world = KernelWorld()
    guard Int(cpuId(&context)) < world.cpuCount else { return }
    // Another CPU armed a timer here, or set the slice.
    if kinds.contains(.timers) { Exec(world).setHardwareTimer(&context) }
    if kinds.contains(.reschedule), threadsAreRunning() { Exec(world).askedToReschedule(&context) }
}

/// This CPU has to stop, for a panic or the debugger. It may be in an NMI, so there is no
/// token, and no lock may be taken.
func stopHere(_ frame: inout trap_frame) { waitAsStopped(&frame) }

/// Until `Platform` has started there is one CPU, and nobody to interrupt.
func sendInterrupt(to cpu: Int, _ kind: InterCpu) {
    if platform.isStarted { platform.value.send(kind, to: cpu) }
}
