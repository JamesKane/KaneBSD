// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// Starting the CPUs, one after another, by CPU 0 (docs/lld/threads.md, Between CPUs), and
// what a CPU does that arrives.
//
// Our number of a CPU is its place in the machine graph's list, whether it starts or not:
// `cpuCount` covers those that are off, too. Such a CPU has a queue that nothing is ever
// put into, since it never says that it schedules, and it is sent no interrupt, since it
// never ran `startHere`.

/// What one CPU is started with.
public struct CpuStart: Sendable {
    public let cpu: Int
    public let id: HardwareId
    /// Its `struct percpu`.
    public let area: UInt64
    /// The end of its idle thread's stack, which is the one that it arrives on.
    public let stackTop: UInt64
}

/// Whether threads may be bound to the CPU: it has started. The boot CPU has from the start.
public func isCpuUsable(_ cpu: Int) -> Bool {
    let world = KernelWorld()
    if cpu < 0 || cpu >= world.cpuCount { return false }
    return cpu == 0 || world[cpu: cpu].isScheduling.load(.sequentiallyConsistent) != 0
}

/// Starts every CPU of the machine. CPU 0 calls it as a thread, with interrupts on. One that
/// does not come is named, and left off.
///
/// For the tests: `prepared` is called for each CPU when all is ready and it is about to be
/// asked to start, and `ended` when it is up, or has been given up.
public func startCpus(
    _ context: inout Sleepable, prepared: (CpuStart, inout Sleepable) -> Void,
    ended: (CpuStart, _ isUp: Bool, inout Sleepable) -> Void
) {
    let world = KernelWorld()
    var cpu = 1
    while cpu < machineCpuCount {
        do throws(Errno) {
            // Also for a CPU that stays off, so that the next one has its own number.
            try addCpuExec()
        } catch {
            log("cpus: no memory, so CPU \(cpu) and those after it stay off")
            return
        }
        withInterruptsMasked { _ in world[cpu: cpu].queue.sliceLength.store(world[cpu: 0].queue.sliceLength.load()) }
        do throws(Errno) {
            try startOne(cpu, &context, prepared: prepared, ended: ended)
        } catch {
            log("cpus: CPU \(cpu) stays off: error \(error.rawValue)")
        }
        cpu += 1
    }
}

/// A stack that stays, which a panic's backtrace can walk.
private func emergencyStack(_ context: inout Sleepable) throws(Errno) -> UInt64 {
    let top = try Stack.make(&context).leak().rawValue
    // Sound: the top of a new stack, which this is from now on.
    unsafe setThreadStack(top: top, isInUse: true)
    return top
}

/// The area of a CPU, zeroed, with what assembly reads of it. It stays.
private func makeArea(_ cpu: Int, _ id: HardwareId, _ context: inout Sleepable) throws(Errno) -> UInt64 {
    let area = directMapped(try allocateFrames(order: 0, .cpuArea).leak()).rawValue
    let low = UInt32(truncatingIfNeeded: id.rawValue)
    #if arch(x86_64)
    let doubleFault = try emergencyStack(&context), nonMaskable = try emergencyStack(&context)
    let machineCheck = try emergencyStack(&context), debug = try emergencyStack(&context)
    // Sound: a new page, which is larger than the area, and four new stacks.
    _ = unsafe amd64_area_init(UnsafeMutableRawPointer(bitPattern: UInt(area))!, UInt32(cpu), low,
                               doubleFault, nonMaskable, machineCheck, debug)
    #else
    let emergency = try emergencyStack(&context)
    // Sound: a new page, which is larger than the area.
    let bytes = unsafe UnsafeMutableRawPointer(bitPattern: UInt(area))!
    // Sound: inside the area, at the offsets that percpu.h asserts.
    unsafe bytes.storeBytes(of: area, toByteOffset: Int(PERCPU_SELF), as: UInt64.self)
    // Sound: the same.
    unsafe bytes.storeBytes(of: UInt32(cpu), toByteOffset: Int(PERCPU_ID), as: UInt32.self)
    // Sound: the same.
    unsafe bytes.storeBytes(of: low, toByteOffset: Int(PERCPU_HARDWARE_ID_LOW), as: UInt32.self)
    // Sound: the same.
    unsafe bytes.storeBytes(of: emergency, toByteOffset: Int(PERCPU_EMERGENCY_STACK_TOP), as: UInt64.self)
    #endif
    return area
}

private func startOne(
    _ cpu: Int, _ context: inout Sleepable, prepared: (CpuStart, inout Sleepable) -> Void,
    ended: (CpuStart, Bool, inout Sleepable) -> Void
) throws(Errno) {
    guard !platform.value.isDisabled(cpu: cpu) else {
        log("cpus: CPU \(cpu) is disabled by the firmware")
        return
    }
    guard let id = platform.value.hardwareId(ofCpu: cpu) else { throw .ENXIO }
    let world = KernelWorld()
    let area = try makeArea(cpu, id, &context)
    try startCpuCaches(of: cpu)
    try makeIdleThread(for: cpu, &context)
    let idle = ThreadRef(world[cpu: cpu].idleThread.load(.relaxed))
    // Sound: the idle thread, which never ends.
    let stackTop = unsafe world.thread(idle).pointee.stackTop.load(ordering: .relaxed)
    // Sound: nothing names this CPU before it is asked for.
    unsafe setHardwareId(of: UInt32(cpu), to: id)

    let start = CpuStart(cpu: cpu, id: id, area: area, stackTop: stackTop)
    // The CPU reads what was written above only after its claim, which the block's release
    // and the claim's acquire order.
    // Sound: the area and the stack are this CPU's alone, and stay, also if it never comes.
    unsafe prepareStart(of: id, stackTop: Address(stackTop),
                        area: UnsafeMutablePointer<percpu>(bitPattern: UInt(area))!)
    prepared(start, &context)
    do throws(Errno) {
        try platform.value.startCpu(cpu)
    } catch {
        _ = giveUpStart(of: id)
        log("cpus: CPU \(cpu), id \(id.rawValue), was not started: error \(error.rawValue)")
        ended(start, false, &context)
        return
    }

    var isUp = waitFor(cpu, seconds: 1, &context)
    if !isUp {
        if giveUpStart(of: id) {
            log("cpus: CPU \(cpu), id \(id.rawValue), did not come, and is left off")
        } else {
            // It has claimed the block, and so read it: it is on its way.
            isUp = waitFor(cpu, seconds: 10, &context)
            if !isUp { log("cpus: CPU \(cpu), id \(id.rawValue), arrived and is not ready, and is left off") }
        }
    }
    ended(start, isUp, &context)
}

private func waitFor(_ cpu: Int, seconds: UInt64, _ context: inout Sleepable) -> Bool {
    let start = platform.value.now()
    while !isCpuUsable(cpu) {
        if platform.value.now() &- start > platform.value.frequency * seconds { return false }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
    }
    return true
}

/// Where an arriving CPU gets to from L1: on its idle thread's stack, with its area and with
/// interrupts masked, on the start table. It becomes that thread.
public func runArrivedCpu() -> Never {
    #if !arch(arm64)
    // arm64's start table has the final one as its kernel half, and by now no user half.
    table_switch(KernelSpace.walker.root.rawValue)
    #endif
    let world = KernelWorld()
    let cpu = Int(cpuHint())
    let idle = ThreadRef(world[cpu: cpu].idleThread.load(.relaxed))
    // Sound: the idle thread, which never ends.
    let stackTop = unsafe world.thread(idle).pointee.stackTop.load(ordering: .relaxed)
    withInterruptsMasked { masked in
        startUserSupportHere()
        platform.value.startHere(&masked)
        // It could not be told anything.
        guard let id = platform.value.hardwareId(ofCpu: cpu), canInterrupt(id) else {
            while true { processor_wait() }
        }
        world[idle].state.store(ThreadState.running.rawValue, .relaxed)
        world[idle].onCpu.store(CpuField.of(cpu), .relaxed)
        // Sound: the idle thread, on whose stack this runs.
        unsafe setCurrentThread(UnsafeMutableRawPointer(bitPattern: UInt(idle.rawValue))!,
                                stackTop: Address(stackTop), &masked)
        // Now it is on, and the interrupts go on without waiting for anybody.
        joinShootDowns(&masked)
    }
    enableInterrupts()
    Exec(world).idleLoop()
}
