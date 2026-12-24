// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

/// The PL011 of QEMU's `virt`, one to one in the boot table.
public let earlyConsolePhysical = Address<Physical>(0x0900_0000)
private let registers = Atomic<UInt>(0x0900_0000)

/// The console that the machine's description names, once there is one.
private let console = Late<Uart>()

/// The final page tables have the console's registers somewhere else. Nothing is written
/// between the change of tables and this.
public func consoleMoved(to address: Address<KernelVirtual>) {
    // Relaxed: one CPU runs, and the others see it with their first look at memory.
    registers.store(UInt(address.rawValue), ordering: .relaxed)
}

/// From here on the console is this UART. Each call of `console_write` goes wholly to one
/// of the two, so no line is lost or doubled.
public func useConsole(_ uart: Uart) throws(Errno) {
    try console.start(uart)
}

/// The console's UART. Until there is one, the UART or firmware call that works before
/// anything has been set up: it knows one address on each ISA, which is right in QEMU.
@c @implementation
public func console_write(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    let isStarted = console.isStarted
    let early = registers.load(ordering: .relaxed)
    for index in 0..<count {
        // Sound: the caller passes `count` bytes.
        let byte = unsafe bytes[index]
        if isStarted {
            if byte == 0x0a { console.value.put(0x0d) }
            console.value.put(byte)
        } else {
            if byte == 0x0a { early_console_putc(early, 0x0d) }
            early_console_putc(early, byte)
        }
    }
}
