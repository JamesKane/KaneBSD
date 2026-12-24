// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import ArchC
import CFoundation
import KernelFoundation

// The I/O APIC: the PC's controller of lines. A line is a global system interrupt, and each
// I/O APIC has those from its base on.

/// The two registers of an I/O APIC are a window: which register, and then its value.
private let windowLock = RegisterLock()

public struct IoApic: InterruptLines, BitwiseCopyable {
    private let registers: UInt64
    /// The first line that it has, and how many.
    public let base: UInt32
    public let count: UInt32

    /// Every line is masked. `ENXIO` when nothing answers.
    public init(registers: Address<KernelVirtual>, base: UInt32) throws(Errno) {
        self.registers = registers.rawValue
        self.base = base
        device_write32(registers.rawValue, 1)  // the version
        let version = device_read32(registers.rawValue + 0x10)
        guard version != 0xffff_ffff else { throw .ENXIO }
        count = (version >> 16 & 0xff) + 1
        for line in base..<base &+ count { write(entry(line), 1 << 16) }
    }

    public func has(_ line: UInt32) -> Bool { line >= base && line - base < count }

    private func entry(_ line: UInt32) -> UInt32 { 0x10 + 2 * (line - base) }

    private func read(_ register: UInt32) -> UInt32 {
        device_write32(registers, register)
        return device_read32(registers + 0x10)
    }

    private func write(_ register: UInt32, _ value: UInt32) {
        device_write32(registers, register)
        device_write32(registers + 0x10, value)
    }

    /// `ENXIO` for a line that is not here, `EOPNOTSUPP` for a CPU that it cannot name
    /// without interrupt remapping, `ENOSPC` when no vector is free.
    public func configure(_ line: UInt32, _ trigger: InterruptTrigger, to cpu: HardwareId) throws(Errno) {
        guard has(line) else { throw .ENXIO }
        guard cpu.rawValue < 0xff else { throw .EOPNOTSUPP }
        var low = UInt32(try LocalApic.vector(for: line)) | 1 << 16
        if trigger == .levelLow || trigger == .edgeFalling { low |= 1 << 13 }
        if trigger == .levelLow || trigger == .levelHigh { low |= 1 << 15 }
        set(line, low, UInt32(cpu.rawValue) << 24)
    }

    /// A line that is a non-maskable interrupt of `cpu`. It is on at once.
    public func configureNonMaskable(_ line: UInt32, _ trigger: InterruptTrigger, to cpu: HardwareId) throws(Errno) {
        guard has(line) else { throw .ENXIO }
        guard cpu.rawValue < 0xff else { throw .EOPNOTSUPP }
        var low: UInt32 = 0x400  // delivery mode NMI
        if trigger == .levelLow || trigger == .edgeFalling { low |= 1 << 13 }
        set(line, low, UInt32(cpu.rawValue) << 24)
    }

    private func set(_ line: UInt32, _ low: UInt32, _ high: UInt32) {
        windowLock.whileHeld {
            write(entry(line), 1 << 16)
            write(entry(line) + 1, high)
            write(entry(line), low)
        }
    }

    private func setMask(_ line: UInt32, _ isMasked: Bool) {
        guard has(line) else { return }
        windowLock.whileHeld {
            let low = read(entry(line)) & ~(1 << 16)
            write(entry(line), low | (isMasked ? 1 << 16 : 0))
        }
    }

    public func unmask(_ line: UInt32) { setMask(line, false) }
    public func mask(_ line: UInt32) { setMask(line, true) }
}
#endif
