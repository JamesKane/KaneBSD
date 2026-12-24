// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

/// The PL011 of QEMU's `virt`, one to one in the boot table.
public let earlyConsolePhysical = Address<Physical>(0x0900_0000)
private let registers = Atomic<UInt>(0x0900_0000)

/// The final page tables have the console's registers somewhere else. Nothing is written
/// between the change of tables and this.
public func consoleMoved(to address: Address<KernelVirtual>) {
    // Relaxed: one CPU runs, and the others see it with their first look at memory.
    registers.store(UInt(address.rawValue), ordering: .relaxed)
}

/// The UART or firmware call that works before anything has been set up.
///
/// It knows one address on each ISA, which is right in QEMU. Finding the console that a
/// real machine has is M1's work.
@c @implementation
public func console_write(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    let registers = registers.load(ordering: .relaxed)
    for index in 0..<count {
        // Sound: the caller passes `count` bytes.
        let byte = unsafe bytes[index]
        if byte == 0x0a { early_console_putc(registers, 0x0d) }
        early_console_putc(registers, byte)
    }
}
