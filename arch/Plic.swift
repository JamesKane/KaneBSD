// SPDX-License-Identifier: BSD-2-Clause
#if arch(riscv64)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The PLIC, and a hart's side of interrupts: its context at the PLIC for the lines,
// and the two interrupts that SBI and the timer raise.
//
// A line is masked by its priority, and not by its context's enable bit: the PLIC ignores
// the end of an interrupt whose line the context has not enabled.

private let plicBase = Atomic<UInt64>(0)
private let lock = RegisterLock()

private enum Register {
    static func priority(_ line: UInt32) -> UInt64 { 4 * UInt64(line) }
    static func enable(_ context: UInt64, _ line: UInt32) -> UInt64 { 0x2000 + 0x80 * context + 4 * UInt64(line / 32) }
    static func threshold(_ context: UInt64) -> UInt64 { 0x20_0000 + 0x1000 * context }
    static func claim(_ context: UInt64) -> UInt64 { 0x20_0004 + 0x1000 * context }
}

/// The context of the hart with our number, or nil.
private func context(of cpu: UInt32) -> UInt64? {
    let stored = cpuWords.value[cpu].interface.load(ordering: .relaxed)
    return stored == 0 ? nil : stored - 1
}

public struct Plic: InterruptLines, BitwiseCopyable {
    private let registers: UInt64
    /// Lines are 1 to 1023.
    private static var limit: UInt32 { 1024 }

    /// No context of a CPU that is known has a line enabled, and each lets every priority
    /// above 0 through.
    public init(registers: Address<KernelVirtual>) {
        self.registers = registers.rawValue
        for cpu in 0..<UInt32(cpuWords.value.count) {
            guard let context = context(of: cpu) else { continue }
            device_write32(registers.rawValue + Register.threshold(context), 0)
            for first in stride(from: UInt32(0), to: Self.limit, by: 32) {
                device_write32(registers.rawValue + Register.enable(context, first), 0)
            }
        }
        plicBase.store(registers.rawValue, ordering: .releasing)
    }

    /// `ENXIO` for a hart that has no context.
    public func configure(_ line: UInt32, _ trigger: InterruptTrigger, to hart: HardwareId) throws(Errno) {
        guard line > 0, line < Self.limit, let target = cpuWords.value.number(of: hart.rawValue),
              let wanted = context(of: target) else { throw .ENXIO }
        mask(line)
        for cpu in 0..<UInt32(cpuWords.value.count) {
            guard let each = context(of: cpu) else { continue }
            let at = registers + Register.enable(each, line)
            let bit: UInt32 = 1 << (line % 32)
            lock.whileHeld {
                let value = device_read32(at)
                device_write32(at, each == wanted ? value | bit : value & ~bit)
            }
        }
    }

    public func unmask(_ line: UInt32) {
        guard line > 0, line < Self.limit else { return }
        // What the handler's owner wrote is seen before the line can arrive.
        device_barrier()
        device_write32(registers + Register.priority(line), 1)
    }

    public func mask(_ line: UInt32) {
        guard line > 0, line < Self.limit else { return }
        device_write32(registers + Register.priority(line), 0)
    }
}

public enum Hart: LocalInterrupts {
    public static func startHere<C: StaysPut & ~Copyable>(_ context: inout C) {
        let cpu = cpuId(&context)
        riscv_disable_each_interrupt()
        riscv_clear_software_interrupt()
        SbiTimer.set(nil)
        // SSIE, STIE, SEIE. They reach the hart when `sstatus` lets them.
        riscv_enable_interrupt(1)
        riscv_enable_interrupt(5)
        riscv_enable_interrupt(9)
        cpuHasStarted(cpu)
    }

    public static func claim(_ source: InterruptSource) -> InterruptEvent {
        switch source.vector {
        case 1:
            riscv_clear_software_interrupt()
            // Cleared before the word is read: what is sent from here on raises it again.
            // QEMU does not check the order.
            riscv_fence()
            return .interCpu(kinds: takeKinds())
        case 5:
            // It stays pending until the next time is set.
            SbiTimer.set(nil)
            return .timer
        case 9:
            let registers = plicBase.load(ordering: .acquiring)
            guard registers != 0, let own = Arch.context(of: cpuHint()) else { return .spurious }
            let line = device_read32(registers + Register.claim(own))
            // What the device wrote before it raised the line is read after. QEMU does not
            // check this.
            device_barrier()
            return line == 0 ? .spurious : .line(line)
        default:
            return .spurious
        }
    }

    public static func finish(_ event: InterruptEvent) {
        guard case .line(let line) = event, let own = Arch.context(of: cpuHint()) else { return }
        // The device has been told, before the PLIC looks at the line again.
        device_barrier()
        device_write32(plicBase.load(ordering: .relaxed) + Register.claim(own), line)
    }

    public static func send(_ kinds: UInt8, to hart: HardwareId) {
        guard post(kinds, to: hart) else { return }
        // The word is written before the hart is interrupted. QEMU does not check this.
        riscv_fence()
        sendSoftwareInterrupt(to: hart)
    }

    /// An ordinary interrupt: a hart that has interrupts masked takes it only afterwards.
    public static func sendStop(to hart: HardwareId) { send(stopKind, to: hart) }
}
#endif
