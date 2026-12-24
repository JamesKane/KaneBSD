// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What L3 needs of the hardware that runs before there are drivers. L1 knows nothing of the
// machine graph: it is given plain values (docs/lld/machine-graph.md, From a block to
// running hardware). One implementation of each is built for an ISA, and named directly.

public enum InterruptTrigger: Sendable { case edgeRising, edgeFalling, edgeBoth, levelHigh, levelLow, asIs }

public enum InterruptEvent {
    /// A line of the machine's interrupt controller.
    case line(UInt32)
    case timer
    /// The bits that `send` was given since the last such event, joined.
    case interCpu(kinds: UInt8)
    case spurious
}

/// The CPU's own side of interrupts: a local APIC, a GIC's CPU interface, or a hart with its
/// place at the PLIC.
public protocol LocalInterrupts {
    /// On each CPU, the first one first. Interrupts are masked, and stay so.
    static func startHere<C: StaysPut & ~Copyable>(_ context: inout C)
    static func claim(_ source: InterruptSource) -> InterruptEvent
    static func finish(_ event: InterruptEvent)
    static func send(_ kinds: UInt8, to cpu: HardwareId)
    /// Reaches a CPU that has interrupts masked, where the hardware can do that: amd64's NMI.
    static func sendStop(to cpu: HardwareId)
}

/// A controller of the machine's lines: an I/O APIC, a GIC's distributor, a PLIC.
public protocol InterruptLines {
    /// The line stays masked.
    func configure(_ line: UInt32, _ trigger: InterruptTrigger, to cpu: HardwareId) throws(Errno)
    func unmask(_ line: UInt32)
    func mask(_ line: UInt32)
}

/// Each CPU's own timer. It interrupts once for each `set`.
public protocol EventTimer {
    static func startHere<C: StaysPut & ~Copyable>(_ context: inout C)
    /// In the counter's units. Nil turns it off. A time that has passed interrupts at once.
    static func set(_ at: UInt64?)
}

/// Counts up at a fixed rate, and is the same on every CPU.
public protocol Counter {
    static func read() -> UInt64
    static var frequency: UInt64 { get }
}

public protocol ConsoleDevice {
    func write(_ bytes: Span<UInt8>)
    /// Nil when nothing has been typed.
    func readByte() -> UInt8?
}
