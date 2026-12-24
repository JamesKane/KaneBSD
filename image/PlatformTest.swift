// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation
import Machine
import Synchronization

// The machine graph, and what `Platform` starts from it: the controllers, the counter, the
// timer and the console, at every boot, after `testArch`, whose handlers pass interrupts on
// once the platform has started.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

// MARK: The graph

/// Room for the graph's text, read back from the message buffer.
// Sound: used by the boot CPU only, in `matchesCorpus`.
nonisolated(unsafe) private var messages = InlineArray<8192, UInt8>(repeating: 0)

/// Logs the graph, and says whether it reads as tests/corpus/ says, line by line.
private func matchesCorpus(_ machine: borrowing Resolved) -> Bool {
    var expected = expectedGraph
    #if arch(arm64)
    if cpu_read_currentel() >> 2 == 2 { expected = expectedGraphAtEL2 }
    #endif
    let marker: StaticString = "--- machine graph ---"
    log("\(marker)")
    machine.report { log($0) }
    var buffer = messages.mutableSpan
    let count = Console.readMessages(into: &buffer)

    let wanted = expected.bytes
    let text = messages.span.bytes
    func byte(_ bytes: RawSpan, _ at: Int) -> UInt8 { bytes.load(fromByteOffset: at, as: UInt8.self) }
    // Where the graph starts: after the marker's line.
    var start = -1
    let length = marker.utf8CodeUnitCount
    for at in 0..<max(count - length, 0) where byte(text, at) == 0x2d {
        var isMarker = byte(text, at + length) == 0x0a
        for index in 0..<length where byte(text, at + index) != marker.bytes.load(fromByteOffset: index, as: UInt8.self) {
            isMarker = false
        }
        if isMarker { start = at + length + 1 }
    }
    guard start >= 0 else { return false }

    // Which hart of QEMU's riscv64 boots is chance, and the CPUs are listed from it on. So
    // the lines that start with "cpu " only have to be there.
    var at = 0
    var here = start
    var line = 1
    var isSame = true
    while at < wanted.byteCount && isSame {
        let isCpu = at + 4 <= wanted.byteCount && here + 4 <= count && byte(wanted, at) == 0x63
            && byte(wanted, at + 1) == 0x70 && byte(wanted, at + 2) == 0x75 && byte(wanted, at + 3) == 0x20
        while at < wanted.byteCount, here < count, byte(wanted, at) == byte(text, here), byte(wanted, at) != 0x0a {
            at += 1
            here += 1
        }
        if isCpu {
            while at < wanted.byteCount, byte(wanted, at) != 0x0a { at += 1 }
            while here < count, byte(text, here) != 0x0a { here += 1 }
        }
        // Both lines end here, or the corpus does.
        isSame = here < count && byte(text, here) == 0x0a && (at >= wanted.byteCount || byte(wanted, at) == 0x0a)
        if isSame {
            at += 1
            here += 1
            line += 1
        }
    }
    // Nothing of the graph follows.
    isSame = isSame && here == count
    if !isSame { log("    the graph differs from the corpus from line \(line) on") }
    return isSame
}

/// Every block is in the state that what it is calls for, and those that run are logged.
private func blocksRun() -> Bool {
    var passed = true
    var timers = 0
    var consoles = 0
    for place in 0..<platform.value.machine.graph.count {
        let id = BlockId(UInt16(place))
        let block = platform.value.machine.graph.block(id)
        let state = platform.value.machine.states.state(of: id)
        var runs = false
        switch block.kind {
        case .interruptController(let kind):
            switch kind {
            case .gicIts, .aplic, .imsic: break
            default: runs = true
            }
        case .timer(let kind):
            switch kind {
            #if arch(x86_64)
            case .localApic, .hpet, .acpiPowerManagement: runs = true
            #elseif arch(arm64)
            case .armGeneric: runs = true
            #elseif arch(riscv64)
            case .riscvSbi: runs = true
            #endif
            default: break
            }
            if runs { timers += 1 }
        case .peer: runs = true
        case .uart:
            runs = platform.value.machine.graph.console == id
            if runs { consoles += 1 }
        case .cpu, .bus:
            if state == .described || state == .disabled { continue }
        default: break
        }
        let isRight = block.isDisabled ? state == .disabled : runs ? state == .started : state == .noDriver
        if !isRight { passed = false }
        if state == .started || !isRight {
            log("    \(isRight ? "runs" : "is wrong"): #\(id.index) \(platform.value.machine.graph.name(block.name))")
        }
    }
    return passed && timers > 0 && consoles == 1 && platform.value.consoleLine != nil
}

// MARK: Interrupts

private func allow() {
    #if arch(x86_64)
    interrupts_restore(0x200)
    #elseif arch(arm64)
    arm64_interrupts_on()
    #elseif arch(riscv64)
    interrupts_restore(2)
    #endif
}

private func wait(_ ticks: UInt64, until done: () -> Bool = { false }) -> Bool {
    let start = platform.value.now()
    while !done() {
        if platform.value.now() &- start > ticks { return false }
        processor_pause()
    }
    return true
}

/// Turns interrupts on until `done`, and then for a moment more, in which nothing further
/// should arrive.
private func receive(within ticks: UInt64, until done: () -> Bool) -> Bool {
    allow()
    let arrived = wait(ticks, until: done)
    _ = wait(platform.value.frequency / 50)
    _ = interrupts_mask()
    return arrived
}

/// One `set`, one interrupt, not before its time and not long after.
private func firesOnce(in ticks: UInt64) -> Bool {
    let second = platform.value.frequency
    let before = platformCounts().timers
    let at = platform.value.now() + ticks
    platform.value.setTimer(at: at)
    let arrived = receive(within: ticks + second, until: { platformCounts().timers != before })
    let counts = platformCounts()
    return arrived && counts.timers == before + 1 && counts.lastTimerAt >= at && counts.lastTimerAt < at + second / 20
}

private func testTimer() {
    let second = platform.value.frequency
    var passed = true
    for _ in 0..<5 where !firesOnce(in: second / 100) { passed = false }
    report("the timer fires once", passed)

    var before = platformCounts().timers
    let now = platform.value.now()
    platform.value.setTimer(at: now - 1000)
    let arrived = receive(within: second, until: { platformCounts().timers != before })
    report("a time that has passed fires at once",
           arrived && platformCounts().timers == before + 1 && platformCounts().lastTimerAt < now + second / 20)

    before = platformCounts().timers
    platform.value.setTimer(at: platform.value.now() + second / 50)
    platform.value.setTimer(at: nil)
    allow()
    _ = wait(second / 10)
    _ = interrupts_mask()
    report("the timer is turned off", platformCounts().timers == before)

    platform.value.setTimer(at: platform.value.now() + second * 10)
    report("the timer is set anew", firesOnce(in: second / 100))
}

private func testInterCpu() {
    let second = platform.value.frequency
    var before = platformCounts().interCpu
    platform.value.send(.reschedule, to: 0)
    platform.value.send(.timers, to: 0)
    platform.value.send(.reschedule, to: 0)
    var arrived = receive(within: second, until: { platformCounts().interCpu != before })
    var counts = platformCounts()
    report("an interrupt to itself, joined", arrived && counts.interCpu == before + 1 && counts.lastInterCpu == 0
        && counts.lastKinds == InterCpu.reschedule.rawValue | InterCpu.timers.rawValue)

    before = counts.interCpu
    let nonMaskable = counts.nonMaskable
    platform.value.sendStop(to: 0)
    #if arch(x86_64)
    arrived = receive(within: second, until: { platformCounts().nonMaskable != nonMaskable })
    counts = platformCounts()
    report("a stop to itself is an NMI", arrived && counts.nonMaskable == nonMaskable + 1 && counts.interCpu == before)
    #else
    arrived = receive(within: second, until: { platformCounts().interCpu != before })
    counts = platformCounts()
    report("a stop to itself", arrived && counts.interCpu == before + 1 && counts.lastKinds == InterCpu.stop.rawValue
        && counts.nonMaskable == nonMaskable)
    #endif
}

#if arch(x86_64)
/// What the second CPU is to do at its next NMI.
private enum Errand: UInt32, AtomicRepresentable {
    case none, join, answer, arm
}

private let errand = Atomic<Errand>(.none)
private let bootTables = Atomic<UInt64>(0)

/// The NMI handler, once the platform runs. The CPU that `testArch` started waits with
/// interrupts masked in `secondary_main`, so an NMI is all that reaches it. The first one
/// makes it do what a CPU that arrives does, and go on with interrupts on.
func testNonMaskable(_ frame: inout TrapFrame) {
    guard cpuHint() != 0 else { return platformNonMaskable(&frame) }
    switch errand.exchange(.none, ordering: .acquiring) {
    case .none: return platformNonMaskable(&frame)
    case .join:
        // It is still on the start table, which maps no registers.
        table_switch(bootTables.load(ordering: .relaxed))
        withInterruptsMasked { platform.value.startHere(&$0) }
        frame.rflags |= 0x200
    case .answer: platform.value.send(.timers, to: 0)
    case .arm: platform.value.setTimer(at: platform.value.now() + platform.value.frequency / 100)
    }
}

private func ask(_ what: Errand, _ cpu: HardwareId) {
    errand.store(what, ordering: .releasing)
    LocalApic.sendStop(to: cpu)
}

private func testSecondCpu() {
    let second = platform.value.frequency
    guard arrivedCpus() == 1, let other = platform.value.hardwareId(ofCpu: 1) else {
        return report("a second CPU", false)
    }
    var before = platformCounts()
    platform.value.sendStop(to: 1)
    _ = wait(second / 50)
    report("no NMI to a CPU that has not started", platformCounts().nonMaskable == before.nonMaskable)

    bootTables.store(cpu_read_cr3(), ordering: .relaxed)
    ask(.join, other)
    let joined = wait(second, until: { canInterrupt(other) })

    before = platformCounts()
    platform.value.send(.shootDown, to: 1)
    let sent = wait(second, until: { platformCounts().interCpu != before.interCpu })
    var counts = platformCounts()
    report("an interrupt to another CPU", joined && sent && counts.lastInterCpu == 1
        && counts.lastKinds == InterCpu.shootDown.rawValue)

    before = counts
    ask(.answer, other)
    let answered = receive(within: second, until: { platformCounts().interCpu != before.interCpu })
    counts = platformCounts()
    report("an interrupt from another CPU", answered && counts.lastInterCpu == 0 && counts.lastKinds == InterCpu.timers.rawValue)

    before = counts
    ask(.arm, other)
    let fired = wait(second, until: { platformCounts().timers != before.timers })
    report("another CPU's timer", fired && platformCounts().lastTimerCpu == 1)

    before = platformCounts()
    platform.value.sendStop(to: 1)
    let stopped = wait(second, until: { platformCounts().nonMaskable != before.nonMaskable })
    report("a stop to another CPU is an NMI", stopped && platformCounts().lastNonMaskableCpu == 1)
}

private func testCounter() {
    let frequency = platform.value.frequency
    log("  counter \(frequency) Hz, \(Tsc.frequencyFromCpu == nil ? "measured" : "as CPUID says")")
    var passed = true
    var clocks = 0
    for index in 0..<2 {
        guard let reference = platform.value.references[index] else { continue }
        clocks += 1
        guard let measured = Tsc.measure(reference) else {
            passed = false
            continue
        }
        log("    by clock \(index): \(measured) Hz")
        let difference = measured > frequency ? measured - frequency : frequency - measured
        if difference > frequency / 100 { passed = false }
    }
    report("the counter agrees with a second clock", passed && clocks > 0)
}
#endif

// MARK: The console

/// Sends one byte with the transmitter's interrupt on, and waits for `done`.
private func interruptByUart(_ uart: Uart, until done: () -> Bool) -> Bool {
    uart.setInterrupts(receive: true, transmit: true)
    uart.put(0x0d)
    return receive(within: platform.value.frequency * 5, until: done)
}

private func quietUart(_ uart: Uart) {
    uart.setInterrupts(receive: true, transmit: false)
    uart.acknowledge()
}

private func lineArrives(_ uart: Uart) -> Bool {
    let before = platformCounts().lines
    return interruptByUart(uart, until: { platformCounts().lines != before }) && platformCounts().lines == before + 1
}

private func ignore(_ context: inout InInterrupt) {}

private func testConsoleDevice() {
    guard let uart = platform.value.console, let line = platform.value.consoleLine else {
        return report("the console's UART", false)
    }
    log("  console on line \(line)")
    // Nothing is logged while the UART talks to itself. A CR does no harm if it is seen.
    let echoed = uart.loopback(0x0d)
    report("a byte comes out of the UART", echoed == 0x0d)
    report("the UART interrupts", lineArrives(uart))

    do throws(Errno) {
        platform.value.mask(line)
        let handler = try platform.value.handle(line, by: nil)
        platform.value.unmask(line)
        var before = platformCounts()
        let arrived = interruptByUart(uart, until: { platformCounts().strays != before.strays })
        var counts = platformCounts()
        quietUart(uart)
        report("a line that nobody has is masked",
               arrived && counts.strays == before.strays + 1 && counts.lines == before.lines + 1)

        // The line must be a level that stays up while nobody tells the UART. The PC's is an
        // edge, and the PLIC of QEMU's riscv64 does not deliver a level again.
        #if arch(arm64)
        _ = try platform.value.handle(line, by: ignore)
        platform.value.unmask(line)
        before = platformCounts()
        let stormed = interruptByUart(uart, until: { platformCounts().storms != before.storms })
        counts = platformCounts()
        _ = receive(within: platform.value.frequency / 20, until: { false })
        report("a storm is masked", stormed && counts.storms == before.storms + 1
            && platformCounts().lines == counts.lines)
        quietUart(uart)
        #endif

        platform.value.mask(line)
        _ = try platform.value.handle(line, by: handler)
        platform.value.unmask(line)
        report("the line works again", lineArrives(uart))
    } catch {
        report("the line table", false)
    }
}

// MARK: All of it

func testPlatform(_ loader: borrowing LoaderMetadata) {
    let memory = KernelDevices()
    do throws(Errno) {
        let machine = try describeMachine(loader, memory)
        log("  the graph has \(machine.graph.count) blocks")
        report("the graph", matchesCorpus(machine))
        try startPlatform(machine, memory)
    } catch {
        log("    error \(error)")
        return report("platform", false)
    }
    report("the blocks that run", blocksRun())
    #if arch(x86_64)
    log("  \(LocalApic.isExtended ? "x2APIC" : "xAPIC") mode, \(ApicTimer.usesDeadline ? "TSC deadline" : "one-shot timer")")
    testCounter()
    #endif
    testTimer()
    testInterCpu()
    #if arch(x86_64)
    testSecondCpu()
    #endif
    testConsoleDevice()
    let counts = platformCounts()
    log("  spurious interrupts \(counts.spurious), strays \(counts.strays), storms \(counts.storms)")
}
