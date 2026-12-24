// SPDX-License-Identifier: BSD-2-Clause
import ArchC

/// The UART or firmware call that works before anything has been set up.
///
/// It knows one address on each ISA, which is right in QEMU. Finding the console that a
/// real machine has is M1's work.
public struct EarlyConsole: ~Copyable {
    public init() {}

    public mutating func write(_ text: StaticString) {
        // The pointer of a StaticString is to `utf8CodeUnitCount` bytes that are never freed.
        for index in 0..<text.utf8CodeUnitCount { write(byte: unsafe text.utf8Start[index]) }
    }

    public mutating func write(bytes: Span<UInt8>) {
        for index in bytes.indices { write(byte: bytes[index]) }
    }

    public mutating func write(hex value: UInt64) {
        write("0x")
        for shift in stride(from: 60, through: 0, by: -4) {
            let digit = UInt8(truncatingIfNeeded: value >> UInt64(shift)) & 0xf
            write(byte: digit < 10 ? 0x30 + digit : 0x57 + digit)
        }
    }

    private mutating func write(byte: UInt8) {
        if byte == 0x0a { early_console_putc(0x0d) }
        early_console_putc(byte)
    }
}
