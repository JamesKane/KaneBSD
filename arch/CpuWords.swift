// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import KernelFoundation
import Synchronization

// What the drivers of interrupts and timers keep for each CPU. The words are filled in once,
// by our numbers, before the first `startHere`.

/// The bit that `sendStop` uses where it is an ordinary interrupt: all but amd64.
public let stopKind: UInt8 = 0x80

public struct CpuWord: ~Copyable {
    public let hardwareId: UInt64
    /// riscv64: the hart's context at the PLIC, plus one. 0: it has none. arm64: the address
    /// of its redistributor, once it has started.
    let interface: Atomic<UInt64>
    /// amd64: the local APIC's pins that are non-maskable lines. Bits 0 and 1: LINT0 and
    /// LINT1. Bits 2 and 3: that one is active low.
    let pins: UInt8
    /// It has run `startHere`, so it can take an interrupt.
    let isStarted: Atomic<Bool>
    /// What was sent to it and not yet taken.
    let kinds: Atomic<UInt32>
    /// What it has taken since `takenKinds` was last asked, for the tests.
    let taken: Atomic<UInt32>
    /// What its timer was set to. All ones: nothing.
    let deadline: Atomic<UInt64>
    /// amd64: the next NMI is a stop.
    let isStopAsked: Atomic<Bool>
}

public struct CpuWords: ~Copyable {
    private var table: Table<CpuWord>

    public init(capacity: Int) throws(Errno) { table = try Table(capacity: capacity) }

    /// The next CPU's, in the order of our numbers.
    public mutating func add(hardwareId: UInt64, context: Int? = nil, pins: UInt8 = 0) throws(Errno) {
        try table.append(CpuWord(hardwareId: hardwareId, interface: Atomic(context.map { UInt64($0) + 1 } ?? 0),
                                 pins: pins, isStarted: Atomic(false), kinds: Atomic(0), taken: Atomic(0), deadline: Atomic(.max),
                                 isStopAsked: Atomic(false)))
    }

    var count: Int { table.count }

    subscript(cpu: UInt32) -> CpuWord {
        // Sound: the table is this value's, and does not change once it is filled.
        @_unsafeSelfDependentResult borrow { table[Int(cpu)] }
    }

    /// Our number of the CPU that the hardware calls `id`.
    func number(of id: UInt64) -> UInt32? {
        for index in 0..<table.count where table[index].hardwareId == id { return UInt32(index) }
        return nil
    }
}

public let cpuWords = Late<CpuWords>()

/// On the CPU itself, at the end of its `startHere`.
func cpuHasStarted(_ cpu: UInt32) {
    // Releasing: whoever sends to it sees what it has set up.
    cpuWords.value[cpu].isStarted.store(true, ordering: .releasing)
}

/// Whether the CPU can take an interrupt.
public func canInterrupt(_ id: HardwareId) -> Bool {
    guard let cpu = cpuWords.value.number(of: id.rawValue) else { return false }
    return cpuWords.value[cpu].isStarted.load(ordering: .acquiring)
}

/// Adds `kinds` to the target's word. False when it cannot take an interrupt. The caller
/// raises the interrupt afterwards.
func post(_ kinds: UInt8, to id: HardwareId) -> Bool {
    guard let cpu = cpuWords.value.number(of: id.rawValue),
          cpuWords.value[cpu].isStarted.load(ordering: .acquiring) else { return false }
    // Releasing: the target sees what was written before the send.
    cpuWords.value[cpu].kinds.bitwiseOr(UInt32(kinds), ordering: .releasing)
    return true
}

/// What was sent to this CPU since the last time. Only once the interrupt has been taken
/// from the hardware, so that what is sent from here on raises another.
func takeKinds() -> UInt8 {
    let cpu = cpuHint()
    let kinds = cpuWords.value[cpu].kinds.exchange(0, ordering: .acquiring)
    cpuWords.value[cpu].taken.bitwiseOr(kinds, ordering: .relaxed)
    return UInt8(truncatingIfNeeded: kinds)
}

/// The kinds of interrupt that the CPU has taken since the last call. For the tests.
public func takenKinds(by cpu: UInt32) -> UInt8 {
    UInt8(truncatingIfNeeded: cpuWords.value[cpu].taken.exchange(0, ordering: .relaxed))
}

/// A lock for registers that two CPUs change by reading and writing back. Interrupts are
/// masked while it is held.
struct RegisterLock: ~Copyable {
    private let isTaken: Atomic<Bool>

    /// Always inlined: only then is a global one plain data.
    @inline(__always) init() { isTaken = Atomic(false) }

    borrowing func whileHeld(_ body: () -> Void) {
        let interrupts = interrupts_mask()
        while isTaken.exchange(true, ordering: .acquiring) { processor_pause() }
        body()
        isTaken.store(false, ordering: .releasing)
        interrupts_restore(interrupts)
    }
}
