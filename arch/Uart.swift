// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The 16550 and the PL011. Both keep the speed that firmware set, so their clocks need not
// be known.

/// A transmitter that has not made room in this many looks is taken to be dead, and is then
/// looked at only once for each byte. A byte takes 87 microseconds at 115200.
private var patience: Int { 100_000 }
private let isStuck = Atomic<Bool>(false)

public struct Uart: ConsoleDevice, BitwiseCopyable {
    private enum Model: BitwiseCopyable {
        /// `stride` bytes from a register to the next, each `width` bytes wide.
        case ns16550(stride: UInt8, width: UInt8)
        case ns16550Ports
        case pl011
    }

    private let model: Model
    /// The address of the registers, or the first port.
    private let base: UInt64

    /// `registers` are mapped as a device, and stay.
    public static func ns16550(registers: Address<KernelVirtual>, stride: UInt8, width: UInt8) -> Uart {
        Uart(model: .ns16550(stride: stride, width: width), base: registers.rawValue)
    }

    #if arch(x86_64)
    public static func ns16550(port: UInt16) -> Uart { Uart(model: .ns16550Ports, base: UInt64(port)) }
    #endif

    public static func pl011(registers: Address<KernelVirtual>) -> Uart { Uart(model: .pl011, base: registers.rawValue) }

    // MARK: The registers

    /// A 16550's register by its number, or a PL011's by its offset.
    private func read(_ register: Int) -> UInt32 {
        switch model {
        case .pl011: return device_read32(base + UInt64(register))
        case .ns16550(let stride, let width):
            let at = base + UInt64(register) * UInt64(stride)
            return switch width {
            case 4: device_read32(at)
            case 2: UInt32(device_read16(at))
            default: UInt32(device_read8(at))
            }
        case .ns16550Ports:
            #if arch(x86_64)
            return UInt32(amd64_inb(UInt16(truncatingIfNeeded: base) &+ UInt16(register)))
            #else
            return 0
            #endif
        }
    }

    private func write(_ register: Int, _ value: UInt32) {
        switch model {
        case .pl011: device_write32(base + UInt64(register), value)
        case .ns16550(let stride, let width):
            let at = base + UInt64(register) * UInt64(stride)
            switch width {
            case 4: device_write32(at, value)
            case 2: device_write16(at, UInt16(truncatingIfNeeded: value))
            default: device_write8(at, UInt8(truncatingIfNeeded: value))
            }
        case .ns16550Ports:
            #if arch(x86_64)
            amd64_outb(UInt16(truncatingIfNeeded: base) &+ UInt16(register), UInt8(truncatingIfNeeded: value))
            #endif
        }
    }

    private var isPl011: Bool { if case .pl011 = model { true } else { false } }

    // PL011: DR, FR, CR, IMSC, ICR. 16550: data, IER, IIR, MCR, LSR.
    private var hasRoom: Bool { isPl011 ? read(0x18) & 0x20 == 0 : read(5) & 0x20 != 0 }
    private var hasByte: Bool { isPl011 ? read(0x18) & 0x10 == 0 : read(5) & 0x01 != 0 }

    // MARK: Bytes

    /// Waits for room, but not for ever. A byte for which there is none is lost.
    public func put(_ byte: UInt8) {
        var looks = isStuck.load(ordering: .relaxed) ? 1 : patience
        while !hasRoom {
            looks -= 1
            if looks <= 0 { return isStuck.store(true, ordering: .relaxed) }
            processor_pause()
        }
        isStuck.store(false, ordering: .relaxed)
        write(0, UInt32(byte))
    }

    public func write(_ bytes: Span<UInt8>) {
        for index in bytes.indices { put(bytes[index]) }
    }

    public func readByte() -> UInt8? {
        hasByte ? UInt8(truncatingIfNeeded: read(0)) : nil
    }

    // MARK: Interrupts

    /// Turns off what firmware may have left on, before the line is connected.
    public func takeOver() {
        if isPl011 {
            write(0x38, 0)
            write(0x44, 0x7ff)
            // UARTEN, TXE, RXE.
            write(0x30, read(0x30) | 0x301)
        } else {
            write(1, 0)
            // DTR, RTS, and OUT2, which on a PC lets the interrupt out.
            write(4, read(4) | 0x0b)
        }
    }

    /// `receive`: when a byte has arrived. `transmit`: when there is room for more.
    public func setInterrupts(receive: Bool, transmit: Bool) {
        if isPl011 {
            // RXIM and RTIM, TXIM.
            write(0x38, (receive ? 0x50 : 0) | (transmit ? 0x20 : 0))
        } else {
            write(1, (receive ? 1 : 0) | (transmit ? 2 : 0))
        }
    }

    /// Lets the line fall, once the bytes that arrived are read.
    public func acknowledge() {
        if isPl011 {
            write(0x44, 0x7ff)
        } else {
            _ = read(2)
        }
    }

    /// Sends a byte through the UART back to itself and leaves it in the receiver, whose
    /// interrupt then brings it in: for a test. False when it did not arrive. The caller
    /// keeps others from writing meanwhile.
    public func loopbackToReceiver(_ byte: UInt8) -> Bool {
        let register = isPl011 ? 0x30 : 4
        let old = read(register)
        for _ in 0..<patience where isPl011 ? read(0x18) & 0x08 != 0 : read(5) & 0x40 == 0 { processor_pause() }
        write(register, old | (isPl011 ? 0x80 : 0x10))
        put(byte)
        var arrived = false
        for _ in 0..<patience where !arrived {
            arrived = hasByte
            processor_pause()
        }
        write(register, old)
        return arrived
    }

    /// Sends a byte through the UART back to itself, and returns what arrived. On hardware
    /// nothing leaves the machine; QEMU's PL011 sends it out as well. For the test at boot,
    /// with interrupts masked.
    public func loopback(_ byte: UInt8) -> UInt8? {
        let register = isPl011 ? 0x30 : 4
        let old = read(register)
        // Not before what was written is out: CR's BUSY, or LSR's TEMT.
        for _ in 0..<patience where isPl011 ? read(0x18) & 0x08 != 0 : read(5) & 0x40 == 0 { processor_pause() }
        // LBE, or LOOP.
        write(register, old | (isPl011 ? 0x80 : 0x10))
        while readByte() != nil {}
        put(byte)
        var arrived: UInt8?
        for _ in 0..<patience {
            arrived = readByte()
            if arrived != nil { break }
            processor_pause()
        }
        write(register, old)
        return arrived
    }
}
