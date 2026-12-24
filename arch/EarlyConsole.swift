// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation

/// The UART or firmware call that works before anything has been set up.
///
/// It knows one address on each ISA, which is right in QEMU. Finding the console that a
/// real machine has is M1's work, and so is a message buffer with a lock.
@c @implementation
public func console_write(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    for index in 0..<count {
        // Sound: the caller passes `count` bytes.
        let byte = unsafe bytes[index]
        if byte == 0x0a { early_console_putc(0x0d) }
        early_console_putc(byte)
    }
}
