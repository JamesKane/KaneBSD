// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The local APIC: a CPU's own side of interrupts, and its timer. In x2APIC mode its
// registers are MSRs, and otherwise a page of memory.

/// The vectors of 16 to 31 are the old controllers', which are masked. Lines have vectors
/// from 48, in the order in which they were configured.
private var firstLineVector: UInt32 { 0x30 }
private var lineVectors: Int { 192 }
private var timerVector: UInt32 { 0xf0 }
private var interCpuVector: UInt32 { 0xf1 }
private var errorVector: UInt32 { 0xfe }
private var spuriousVector: UInt32 { 0xff }

private enum Register {
    static var priority: UInt32 { 0x80 }
    static var endOfInterrupt: UInt32 { 0xb0 }
    static var spurious: UInt32 { 0xf0 }
    static var command: UInt32 { 0x300 }
    static var commandHigh: UInt32 { 0x310 }
    static var timerEntry: UInt32 { 0x320 }
    static var lint0: UInt32 { 0x350 }
    static var lint1: UInt32 { 0x360 }
    static var errorEntry: UInt32 { 0x370 }
    static var timerStart: UInt32 { 0x380 }
    static var timerCount: UInt32 { 0x390 }
    static var timerDivide: UInt32 { 0x3e0 }
}

/// 0 before `prepare`. 1: the registers are memory. 2: x2APIC.
private let mode = Atomic<UInt32>(0)
private let page = Atomic<UInt64>(0)

/// Which line has which vector: the line plus one, or 0.
struct VectorTable: ~Copyable { let lines: InlineArray<192, Atomic<UInt32>> }
private let vectors = Late<VectorTable>()

private func read(_ register: UInt32) -> UInt32 {
    mode.load(ordering: .relaxed) == 2
        ? UInt32(truncatingIfNeeded: amd64_rdmsr(0x800 + register / 16))
        : device_read32(page.load(ordering: .relaxed) + UInt64(register))
}

private func write(_ register: UInt32, _ value: UInt32) {
    if mode.load(ordering: .relaxed) == 2 {
        amd64_wrmsr(0x800 + register / 16, UInt64(value))
    } else {
        device_write32(page.load(ordering: .relaxed) + UInt64(register), value)
    }
}

public enum LocalApic: LocalInterrupts {
    /// Before the first `startHere`. `registers` is the mapped page, which x2APIC mode does
    /// not use.
    public static func prepare(registers: Address<KernelVirtual>) throws(Errno) {
        try vectors.start(VectorTable(lines: InlineArray { _ in Atomic(0) }))
        page.store(registers.rawValue, ordering: .relaxed)
        mode.store(amd64_cpuid(1, 0).ecx & 1 << 21 != 0 ? 2 : 1, ordering: .releasing)
    }

    public static var isPrepared: Bool { mode.load(ordering: .acquiring) != 0 }
    public static var isExtended: Bool { mode.load(ordering: .relaxed) == 2 }

    /// The old controllers, all lines. Their vectors go to 32 to 47, which nothing takes.
    public static func maskOldControllers() {
        for (port, value): (UInt16, UInt8) in [(0x20, 0x11), (0xa0, 0x11), (0x21, 0x20), (0xa1, 0x28),
                                               (0x21, 4), (0xa1, 2), (0x21, 1), (0xa1, 1),
                                               (0x21, 0xff), (0xa1, 0xff)] as InlineArray<10, (UInt16, UInt8)> {
            amd64_outb(port, value)
        }
    }

    public static func startHere<C: StaysPut & ~Copyable>(_ context: inout C) {
        let base = amd64_rdmsr(UInt32(AMD64_MSR_APIC_BASE))
        // From off to x2APIC only by way of the other mode.
        amd64_wrmsr(UInt32(AMD64_MSR_APIC_BASE), base | 0x800)
        if isExtended { amd64_wrmsr(UInt32(AMD64_MSR_APIC_BASE), base | 0xc00) }
        write(Register.priority, 0)
        write(Register.spurious, 0x100 | spuriousVector)
        write(Register.timerEntry, 1 << 16 | timerVector)
        write(Register.errorEntry, 1 << 16 | errorVector)
        let cpu = cpuId(&context)
        let pins = cpuWords.value[cpu].pins
        for (pin, register): (UInt8, UInt32) in [(0, Register.lint0), (1, Register.lint1)] as InlineArray<2, (UInt8, UInt32)> {
            // Delivery mode NMI, or masked.
            let low: UInt32 = pins & 4 << pin != 0 ? 1 << 13 : 0
            write(register, pins & 1 << pin != 0 ? 0x400 | low : 1 << 16)
        }
        cpuHasStarted(cpu)
    }

    /// The vector of a line, which it keeps.
    static func vector(for line: UInt32) throws(Errno) -> UInt8 {
        guard line < .max else { throw .EINVAL }
        for index in 0..<lineVectors where vectors.value.lines[index].load(ordering: .acquiring) == line + 1 {
            return UInt8(truncatingIfNeeded: firstLineVector + UInt32(index))
        }
        for index in 0..<lineVectors
        where vectors.value.lines[index].compareExchange(expected: 0, desired: line + 1, ordering: .releasing).exchanged {
            return UInt8(truncatingIfNeeded: firstLineVector + UInt32(index))
        }
        throw .ENOSPC
    }

    public static func claim(_ source: InterruptSource) -> InterruptEvent {
        switch source.vector {
        case spuriousVector: return .spurious
        case timerVector: return ApicTimer.claim()
        case interCpuVector: return .interCpu(kinds: takeKinds())
        default:
            let index = Int(source.vector) - Int(firstLineVector)
            if index >= 0, index < lineVectors {
                let line = vectors.value.lines[index].load(ordering: .acquiring)
                if line != 0 { return .line(line - 1) }
            }
            // A vector that no line has. No controller has a line of this number.
            return .line(.max - source.vector)
        }
    }

    public static func finish(_ event: InterruptEvent) {
        if case .spurious = event { return }
        write(Register.endOfInterrupt, 0)
    }

    /// Writes the interrupt command. False when the last one is not taken after a while.
    static func command(_ destination: UInt32, _ low: UInt32) -> Bool {
        if isExtended {
            // A write of this MSR does not wait for earlier stores, which the other CPU
            // must see. QEMU does not show this.
            device_barrier()
            amd64_wrmsr(0x830, UInt64(destination) << 32 | UInt64(low))
            return true
        }
        // Two registers: nothing may send between the two writes. A store to memory is
        // ordered before these writes, which are not cached.
        let interrupts = interrupts_mask()
        defer { interrupts_restore(interrupts) }
        var looks = 1_000_000
        while read(Register.command) & 0x1000 != 0 {
            looks -= 1
            if looks == 0 { return false }
            processor_pause()
        }
        write(Register.commandHigh, destination << 24)
        write(Register.command, low)
        return true
    }

    public static func send(_ kinds: UInt8, to cpu: HardwareId) {
        guard post(kinds, to: cpu) else { return }
        _ = command(UInt32(truncatingIfNeeded: cpu.rawValue), 0x4000 | interCpuVector)
    }

    /// An NMI. Only to a CPU that has a table of vectors: the caller sees to that.
    public static func sendStop(to cpu: HardwareId) {
        if cpuWords.isStarted, let number = cpuWords.value.number(of: cpu.rawValue) {
            cpuWords.value[number].isStopAsked.store(true, ordering: .releasing)
        }
        _ = command(UInt32(truncatingIfNeeded: cpu.rawValue), 0x4400)
    }

    /// In the NMI handler: whether this one is a stop. Once for each `sendStop`.
    public static func takeStop() -> Bool {
        cpuWords.isStarted && cpuWords.value[cpuHint()].isStopAsked.exchange(false, ordering: .acquiring)
    }
}

/// The local APIC's timer: at a TSC deadline where the CPU has that, and otherwise once
/// after a count that is measured against the TSC.
public enum ApicTimer: EventTimer {
    /// The APIC timer's ticks for each tick of the TSC, times 2^32. 0: not measured.
    private static let ratio = Atomic<UInt64>(0)

    public static var usesDeadline: Bool { amd64_cpuid(1, 0).ecx & 1 << 24 != 0 }

    public static func startHere<C: StaysPut & ~Copyable>(_ context: inout C) {
        if usesDeadline {
            write(Register.timerEntry, 1 << 18 | timerVector)
            // The mode is in force before the first write of the deadline. QEMU does not
            // show this.
            device_barrier()
            amd64_wrmsr(0x6e0, 0)
        } else {
            write(Register.timerDivide, 0xb)  // by 1
            if ratio.load(ordering: .relaxed) == 0 { measure() }
            write(Register.timerEntry, timerVector)
            write(Register.timerStart, 0)
        }
        cpuWords.value[cpuId(&context)].deadline.store(.max, ordering: .relaxed)
    }

    private static func measure() {
        write(Register.timerEntry, 1 << 16 | timerVector)
        write(Register.timerStart, .max)
        let start = Tsc.read(), span = Tsc.frequency / 100
        while Tsc.read() &- start < span {}
        let counted = UInt64(UInt32.max - read(Register.timerCount))
        let taken = Tsc.read() &- start
        write(Register.timerStart, 0)
        // Below 2^32, so the shift loses nothing.
        ratio.store((counted << 32) / taken, ordering: .relaxed)
    }

    private static func program(_ at: UInt64) {
        if usesDeadline {
            // 0 would turn it off. A time that has passed interrupts at once.
            amd64_wrmsr(0x6e0, at == .max ? 0 : max(at, 1))
        } else if at == .max {
            write(Register.timerStart, 0)
        } else {
            let now = Tsc.read()
            let distance = at > now ? at - now : 0
            let product = distance.multipliedFullWidth(by: ratio.load(ordering: .relaxed))
            let count = product.high >= 1 << 31 ? UInt64(UInt32.max) : (product.high << 32 | product.low >> 32) + 1
            // A count that does not reach is made again when it ends: see `claim`.
            write(Register.timerStart, UInt32(truncatingIfNeeded: min(count, UInt64(UInt32.max))))
        }
    }

    /// The caller stays on its CPU.
    public static func set(_ at: UInt64?) {
        let interrupts = interrupts_mask()
        defer { interrupts_restore(interrupts) }
        cpuWords.value[cpuHint()].deadline.store(at ?? .max, ordering: .relaxed)
        program(at ?? .max)
    }

    /// The interrupt is an edge, so one can arrive that an earlier `set` asked for, and a
    /// count or an emulated deadline can end before its time. Neither is the timer's.
    static func claim() -> InterruptEvent {
        let cpu = cpuHint()
        let at = cpuWords.value[cpu].deadline.load(ordering: .relaxed)
        if at != .max, Tsc.read() >= at {
            cpuWords.value[cpu].deadline.store(.max, ordering: .relaxed)
            return .timer
        }
        // In deadline mode too: QEMU's TCG raises it a little before the TSC is there, and
        // clears the register.
        if at != .max { program(at) }
        write(Register.endOfInterrupt, 0)
        return .spurious
    }
}
#endif
