// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import Synchronization

// The other CPUs, at every boot: how each one starts, and that each runs threads, has its
// timer, and can be interrupted by each of the others.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private func counter() -> UInt64 { platform.value.now() }
private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.frequency / 1000 * count }

/// Spins until `condition` holds, for at most five seconds.
private func soon(_ condition: () -> Bool) -> Bool {
    let start = counter()
    while !condition() {
        if counter() &- start > milliseconds(5000) { return false }
        processor_pause()
    }
    return true
}

/// How many CPUs threads may be bound to.
func usableCpus() -> Int {
    var count = 0
    for cpu in 0..<KernelWorld().cpuCount where isCpuUsable(cpu) { count += 1 }
    return count
}

/// The `index`th of them, counted from 0.
func usableCpu(_ index: Int) -> Int {
    var left = index
    for cpu in 0..<KernelWorld().cpuCount where isCpuUsable(cpu) {
        if left == 0 { return cpu }
        left -= 1
    }
    panic("there are not \(index + 1) CPUs")
}

// MARK: Starting

private var pattern: UInt64 { 0x5afe_5afe_5afe_5afe }

private let startFailures = Atomic<Int>(0)
private let isRefusedRight = Atomic<Bool>(false)
private let refusedCpu = Atomic<Int>(-1)
private let arrivalsBefore = Atomic<UInt32>(0)
private let nonMaskableBefore = Atomic<UInt64>(0)

private func word(_ address: UInt64) -> UnsafeMutablePointer<UInt64> {
    // Sound: only of the areas and stacks of CPUs that the start gave the test.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!
}

private func load(_ address: UInt64) -> UInt64 {
    // Sound: see `word`.
    unsafe word(address).pointee
}

private func check(_ passed: Bool, _ cpu: Int, _ what: StaticString) {
    if passed { return }
    log("    CPU \(cpu): \(what)")
    startFailures.wrappingAdd(1, ordering: .relaxed)
}

private func prepared(_ start: CpuStart, _ context: inout Sleepable) {
    // Nothing is sent to a CPU that has not started: an NMI would reset it.
    nonMaskableBefore.store(platformCounts().nonMaskable, ordering: .relaxed)
    platform.value.send(.timers, to: start.cpu)
    platform.value.sendStop(to: start.cpu)
    arrivalsBefore.store(arrivedCpus(), ordering: .relaxed)
    if start.cpu != refusedCpu.load(ordering: .relaxed) { return }
    // Given up before it comes: it must halt, and leave the stack and the area alone. The
    // top word is left, which the idle thread's saved stack pointer is in.
    check(giveUpStart(of: start.id), start.cpu, "the block was not taken back")
    for address in stride(from: start.stackTop - StackSlot.stackSize, to: start.stackTop - 8, by: 8) {
        // Sound: see `word`. The stack's thread has never run.
        unsafe word(address).pointee = pattern
    }
}

/// Whether the firmware counts the CPU as running. amd64 has no one to ask.
private func isOn(_ id: HardwareId) -> Bool {
    #if arch(x86_64)
    true
    #elseif arch(arm64)
    isPoweredOn(id)
    #elseif arch(riscv64)
    // SBI's state of a hart: 0 is started.
    riscv_sbi(0x48534D, 2, UInt(id.rawValue), 0, 0, 0).value == 0
    #endif
}

private func refused(_ start: CpuStart, _ context: inout Sleepable) {
    let before = arrivalsBefore.load(ordering: .relaxed)
    var passed = arrivedCpus() == before && giveUpStart(of: start.id) && isOn(start.id)
    for address in stride(from: start.stackTop - StackSlot.stackSize, to: start.stackTop - 8, by: 8)
    where load(address) != pattern {
        passed = false
    }
    passed = passed && load(start.area + UInt64(PERCPU_THREAD)) == 0
    #if arch(riscv64)
    // `prepareStart` writes it there.
    passed = passed && load(start.area + UInt64(PERCPU_KERNEL_STACK_TOP)) == start.stackTop - 16
    #else
    passed = passed && load(start.area + UInt64(PERCPU_KERNEL_STACK_TOP)) == 0
    #endif
    #if arch(arm64)
    passed = passed && load(start.area + UInt64(PERCPU_ON_EMERGENCY_STACK)) == 0
    #endif
    #if arch(x86_64)
    // Its TSS was never loaded.
    passed = passed && load(start.area + UInt64(AMD64_AREA_GDT) + 8 * 9) >> 40 & 0xff == 0x89
    #endif
    let nonMaskable = platformCounts().nonMaskable
    platform.value.sendStop(to: start.cpu)
    sleepThread(until: counter() + milliseconds(20), &context)
    passed = passed && platformCounts().nonMaskable == nonMaskable && !isCpuUsable(start.cpu)
    do throws(Errno) {
        _ = try spawn(Named.self, makeArena(), "never", priority: 120, on: .cpu(start.cpu), &context)
        passed = false
    } catch {
        passed = passed && error == .EINVAL
    }
    isRefusedRight.store(passed, ordering: .relaxed)
}

private func ended(_ start: CpuStart, _ isUp: Bool, _ context: inout Sleepable) {
    let cpu = start.cpu
    if cpu == refusedCpu.load(ordering: .relaxed) {
        check(!isUp, cpu, "it came although it was refused")
        return refused(start, &context)
    }
    check(isUp, cpu, "it did not come")
    if !isUp { return }
    check(platformCounts().nonMaskable == nonMaskableBefore.load(ordering: .relaxed), cpu,
          "an NMI reached it before it had started")
    let arrival = lastArrival()
    check(arrivedCpus() == arrivalsBefore.load(ordering: .relaxed) + 1, cpu, "not one arrival")
    check(arrival.id == UInt32(cpu) && arrival.area == start.area, cpu, "not with its own number and area")
    check(arrival.stack < start.stackTop && arrival.stack >= start.stackTop - StackSlot.stackSize, cpu,
          "not on its idle thread's stack")
    // From the arrival: by now it may run other threads than its idle thread.
    check(arrival.kernelStackTop == start.stackTop - 16, cpu,
          "its area has not its stack's top")
    check(!giveUpStart(of: start.id), cpu, "it did not claim the block")
    #if arch(x86_64)
    check(load(start.area + UInt64(AMD64_AREA_GDT) + 8 * 9) >> 40 & 0xff == 0x8b, cpu, "its TSS is not loaded")
    #elseif arch(arm64)
    check(startBlockExpects() == UInt64(START_ARRIVED), cpu, "the block does not say that it arrived")
    #endif
}

/// Starts the other CPUs, and tests each as it comes. `debug.kane.test_refuse_cpu` names one
/// that is given up before it is asked to start.
func startAndTestCpus(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    if let refuse = loader.number(of: "debug.kane.test_refuse_cpu") {
        refusedCpu.store(Int(refuse), ordering: .relaxed)
    }
    let start = counter()
    startCpus(&context, prepared: prepared, ended: ended)
    log("  \(usableCpus()) of \(KernelWorld().cpuCount) CPUs run, started in \((counter() - start) / milliseconds(1)) ms")
    report("the CPUs start", startFailures.load(ordering: .relaxed) == 0)
    if refusedCpu.load(ordering: .relaxed) >= 0 {
        report("a refused CPU halts and stays off", isRefusedRight.load(ordering: .relaxed))
    }
}

// MARK: What each CPU does

private struct Arena: Counted, ~Copyable {
    let references = RefCount()
    let inside = Atomic<Int>(0)
    let failures = Atomic<Int>(0)

    func check(_ passed: Bool, _ what: StaticString) {
        if passed { return }
        log("    CPU \(cpuHint()): \(what)")
        failures.wrappingAdd(1, ordering: .relaxed)
    }
}

private func makeArena() -> Ref<Arena> {
    guard let arena = Ref(Arena()) else { panic("no memory") }
    return arena
}

/// Runs `B` on each CPU from the `index`th on, at once, and joins them. False when one was
/// not made.
private func onEachCpu<B: ThreadBody>(
    _ body: B.Type, _ object: borrowing Ref<B.Object>, from index: Int, _ context: inout Sleepable
) -> Bool {
    if index == usableCpus() { return true }
    let cpu = usableCpu(index)
    do throws(Errno) {
        let thread = try spawn(body, object.share(), ThreadName("on cpu", cpu), priority: 120, on: .cpu(cpu), &context)
        let rest = onEachCpu(body, object, from: index + 1, &context)
        thread.join(&context)
        return rest
    } catch {
        return false
    }
}

private func onEachCpu<B: ThreadBody>(_ body: B.Type, _ context: inout Sleepable) -> Bool where B.Object == Arena {
    let arena = makeArena()
    return onEachCpu(body, arena, from: 0, &context) && arena.object.failures.load(ordering: .relaxed) == 0
}

/// Every thread is named by the CPU it is bound to, and all are on their CPUs at once.
private enum Named: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let cpu = Int(cpuHint())
        let name = KernelWorld().currentThread()
        // Sound: the current thread.
        let bytes = unsafe UnsafePointer<Thread>(bitPattern: UInt(name.rawValue))!.pointee.name.bytes
        // "on cpu N".
        arena.object.check(Int(bytes[7]) - 0x30 == cpu, "a thread is not on the CPU it is bound to")
        #if arch(x86_64)
        arena.object.check(platform.value.hardwareId(ofCpu: cpu)?.rawValue == UInt64(amd64_apic_id()), "not its APIC id")
        #elseif arch(arm64)
        arena.object.check(platform.value.hardwareId(ofCpu: cpu)?.rawValue == arm64_read_mpidr() & 0xff_00ff_ffff,
                           "not its MPIDR")
        #endif
        arena.object.inside.wrappingAdd(1, ordering: .relaxed)
        // Nobody sleeps, so each of them has its CPU.
        arena.object.check(soon { arena.object.inside.load(ordering: .relaxed) == usableCpus() }, "not all run at once")
    }
}

// MARK: Timers

private struct Alarm: Counted, ~Copyable {
    let references = RefCount()
    let timer: Timer<Ringing>
    let firedOn = Atomic<Int>(-1)
    let fires = Atomic<Int>(0)
    let isFiring = Atomic<Bool>(false)
    let isOver = Atomic<Bool>(false)
    /// How long `fire` takes, and whether it arms the timer again.
    let takes = Atomic<UInt64>(0)
    let isArmingAgain = Atomic<Bool>(false)

    init() throws(Errno) { timer = try Timer() }
}

private struct Ringing: TimerBody {
    static func fire(_ alarm: borrowing Alarm, _ context: inout InInterrupt) {
        alarm.firedOn.store(Int(cpuHint()), ordering: .relaxed)
        alarm.isFiring.store(true, ordering: .releasing)
        let end = counter() + alarm.takes.load(ordering: .relaxed)
        while counter() < end { processor_pause() }
        if alarm.isArmingAgain.load(ordering: .relaxed) { alarm.timer.armAgain(at: now() + .milliseconds(1), &context) }
        alarm.fires.wrappingAdd(1, ordering: .relaxed)
        alarm.isOver.store(true, ordering: .releasing)
    }
}

private func makeAlarm() -> Ref<Alarm> {
    do throws(Errno) {
        guard let alarm = Ref(try Alarm()) else { panic("no memory") }
        return alarm
    } catch {
        panic("no memory for a timer: \(error)")
    }
}

/// A timer that is made here fires here, while the CPU is busy and while it is idle.
private enum Ticking: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) {
        let cpu = Int(cpuHint())
        let alarm = makeAlarm()
        alarm.object.timer.arm(at: now() + .milliseconds(5), for: alarm, &context)
        arena.object.check(soon { alarm.object.fires.load(ordering: .relaxed) == 1 }, "its timer does not fire")
        arena.object.check(alarm.object.firedOn.load(ordering: .relaxed) == cpu, "its timer fires elsewhere")
        alarm.object.timer.arm(at: now() + .milliseconds(5), for: alarm, &context)
        sleepThread(until: counter() + milliseconds(50), &context)
        arena.object.check(alarm.object.fires.load(ordering: .relaxed) == 2, "its timer does not wake it from idle")
        alarm.object.timer.stop(&context)
    }
}

/// The timer's home is the `home`th CPU, and it is armed and stopped on another, while it
/// fires at home.
private struct Stopping: Counted, ~Copyable {
    let references = RefCount()
    let alarm = Atomic<UInt>(0)
    let isRight = Atomic<Bool>(true)
    let isArmingAgain = Atomic<Bool>(false)
}

private enum MakeAtHome: ThreadBody {
    static func run(_ stopping: consuming Ref<Stopping>, _ context: inout Sleepable) {
        stopping.object.alarm.store(makeAlarm().leak(), ordering: .releasing)
    }
}

private enum StopFromAway: ThreadBody {
    static func run(_ stopping: consuming Ref<Stopping>, _ context: inout Sleepable) {
        // Sound: from `leak` in `MakeAtHome`, and taken back here once.
        let alarm = unsafe Ref<Alarm>(adopting: stopping.object.alarm.load(ordering: .acquiring))
        let isArmingAgain = stopping.object.isArmingAgain.load(ordering: .relaxed)
        alarm.object.takes.store(milliseconds(5), ordering: .relaxed)
        alarm.object.isArmingAgain.store(isArmingAgain, ordering: .relaxed)
        var passed = true
        for _ in 0..<5 {
            alarm.object.isFiring.store(false, ordering: .relaxed)
            alarm.object.isOver.store(false, ordering: .relaxed)
            alarm.object.timer.arm(at: now() + .milliseconds(1), for: alarm, &context)
            passed = soon { alarm.object.isFiring.load(ordering: .acquiring) } && passed
            alarm.object.timer.stop(&context)
            // Relaxed: `stop` is what orders it.
            passed = alarm.object.isOver.load(ordering: .relaxed) && passed
            passed = alarm.object.firedOn.load(ordering: .relaxed) != Int(cpuHint()) && passed
        }
        // And nothing is armed any more.
        let fires = alarm.object.fires.load(ordering: .relaxed)
        sleepThread(until: counter() + milliseconds(20), &context)
        passed = alarm.object.fires.load(ordering: .relaxed) == fires && passed
        if !passed { stopping.object.isRight.store(false, ordering: .relaxed) }
    }
}

private func testStopWhileFiring(_ context: inout Sleepable) -> Bool {
    let count = usableCpus()
    var passed = true
    for home in 0..<count where count > 1 {
        for isArmingAgain in [false, true] as InlineArray<2, Bool> {
            guard let stopping = Ref(Stopping()) else { return false }
            stopping.object.isArmingAgain.store(isArmingAgain, ordering: .relaxed)
            do throws(Errno) {
                try spawn(MakeAtHome.self, stopping.share(), "at home", priority: 120, on: .cpu(usableCpu(home)),
                          &context).join(&context)
                try spawn(StopFromAway.self, stopping.share(), "away", priority: 120,
                          on: .cpu(usableCpu((home + 1) % count)), &context).join(&context)
            } catch {
                return false
            }
            passed = stopping.object.isRight.load(ordering: .relaxed) && passed
        }
    }
    return passed
}

// MARK: Interrupts between CPUs

/// From this CPU to each of the others, one after another.
private func interruptOthers(_ arena: borrowing Ref<Arena>) {
    let from = Int(cpuHint())
    for to in 0..<KernelWorld().cpuCount where to != from && isCpuUsable(to) {
        _ = takenKinds(by: UInt32(to))
        platform.value.send(.timers, to: to)
        var taken: UInt8 = 0
        arena.object.check(soon {
            taken |= takenKinds(by: UInt32(to))
            return taken & InterCpu.timers.rawValue != 0
        }, "an interrupt to another CPU does not arrive")
        #if arch(x86_64)
        let before = platformCounts().nonMaskable
        platform.value.sendStop(to: to)
        arena.object.check(soon {
            platformCounts().nonMaskable == before + 1 && platformCounts().lastNonMaskableCpu == UInt32(to)
        }, "a stop to another CPU is not an NMI there")
        #endif
    }
}

private func testPairs(_ context: inout Sleepable) -> Bool {
    let arena = makeArena()
    for index in 0..<usableCpus() {
        do throws(Errno) {
            try spawn(Pairs.self, arena.share(), "pairs", priority: 120, on: .cpu(usableCpu(index)),
                      &context).join(&context)
        } catch {
            return false
        }
    }
    return arena.object.failures.load(ordering: .relaxed) == 0
}

private enum Pairs: ThreadBody {
    static func run(_ arena: consuming Ref<Arena>, _ context: inout Sleepable) { interruptOthers(arena) }
}

#if !arch(x86_64)
/// The other CPUs are told to forget by the hardware or the firmware, a few pages and many,
/// which take different paths. A call that fails is a panic.
private func forgetOnOthers() {
    var others = CpuSet()
    for index in 1..<usableCpus() { others.insert(UInt32(usableCpu(index))) }
    for pages in [2, 1000] as InlineArray<2, Int> {
        invalidateOthers(PageRange(start: Address(0x4000_0000), pages: pages), others)
    }
}
#endif

func testCpus(_ context: inout Sleepable) {
    #if !arch(x86_64)
    forgetOnOthers()
    #endif
    report("each CPU runs threads", onEachCpu(Named.self, &context))
    report("each CPU's timer fires", onEachCpu(Ticking.self, &context))
    report("an interrupt between each pair of CPUs", testPairs(&context))
    report("a timer is stopped while it fires on another CPU", testStopWhileFiring(&context))
}
