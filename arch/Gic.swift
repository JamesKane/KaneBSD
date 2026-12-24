// SPDX-License-Identifier: BSD-2-Clause
#if arch(arm64) && hasFeature(Embedded)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// GICv3: a distributor for the machine's lines, a redistributor for each CPU's own, and
// the CPU interface in system registers. Affinity routing is on, everything is in group 1
// and has one priority.

/// The distributor's offsets, and those of a redistributor's frame for SGIs and PPIs.
private enum Register {
    static var control: UInt64 { 0 }
    static var type: UInt64 { 4 }
    static var group: UInt64 { 0x80 }
    static var enable: UInt64 { 0x100 }
    static var disable: UInt64 { 0x180 }
    static var clearPending: UInt64 { 0x280 }
    static var priority: UInt64 { 0x400 }
    static var configuration: UInt64 { 0xc00 }
    static var route: UInt64 { 0x6000 }
    /// Of a redistributor's first frame.
    static var redistributorType: UInt64 { 8 }
    static var waker: UInt64 { 0x14 }
    /// The frame for SGIs and PPIs follows the first one.
    static var privateFrame: UInt64 { 0x1_0000 }
}

/// Four bytes of one priority.
private var priorities: UInt32 { 0xa0a0_a0a0 }
private var stopSgi: UInt32 { 0 }

private let distributorBase = Atomic<UInt64>(0)
/// The ARM timer's PPI, or 0.
private let timerPpi = Atomic<UInt32>(0)

/// Where the redistributors are: ranges of them, one after another in each.
struct Redistributors: ~Copyable {
    let starts: InlineArray<8, Atomic<UInt64>>
    let ends: InlineArray<8, Atomic<UInt64>>
}
private let regions = Late<Redistributors>()

/// Until the register's write has taken effect. The bit is that of the distributor, or of a
/// redistributor's first frame.
private func waitWritten(_ control: UInt64, _ bit: UInt32) {
    var looks = 1_000_000
    while device_read32(control) & bit != 0, looks > 0 {
        looks -= 1
        processor_pause()
    }
}

private var mpidrAffinity: UInt64 {
    let mpidr = arm64_read_mpidr()
    return mpidr & 0xff_ffff | (mpidr >> 32 & 0xff) << 24
}

private var isAtEL2: Bool { cpu_read_currentel() >> 2 == 2 }

/// The redistributor of this CPU, found by its affinity. 0 when none has it.
private func findRedistributor() -> UInt64 {
    let wanted = mpidrAffinity
    for region in 0..<8 {
        var at = regions.value.starts[region].load(ordering: .relaxed)
        let end = regions.value.ends[region].load(ordering: .relaxed)
        while at != 0, at + 2 * 0x1_0000 <= end {
            let type = device_read64(at + Register.redistributorType)
            if type >> 32 == wanted { return at }
            if type & 1 << 4 != 0 { break }  // the last
            // With virtual LPIs it has two more frames.
            at += type & 2 != 0 ? 0x4_0000 : 0x2_0000
        }
    }
    return 0
}

/// A CPU's side.
public enum Gic: LocalInterrupts {
    /// Before the first `startHere`: the mapped ranges of the redistributors.
    public static func prepare(redistributors count: Int, _ range: (Int) -> (start: Address<KernelVirtual>, size: UInt64))
        throws(Errno) {
        guard count <= 8 else { throw .EOPNOTSUPP }
        try regions.start(Redistributors(starts: InlineArray { _ in Atomic(0) }, ends: InlineArray { _ in Atomic(0) }))
        for index in 0..<count {
            let (start, size) = range(index)
            regions.value.starts[index].store(start.rawValue, ordering: .relaxed)
            regions.value.ends[index].store(start.rawValue + size, ordering: .relaxed)
        }
    }

    /// A CPU that has no redistributor cannot take an interrupt, and is not counted as
    /// started.
    public static func startHere<C: StaysPut & ~Copyable>(_ context: inout C) {
        let cpu = cpuId(&context)
        let first = findRedistributor()
        guard first != 0 else { return log("gic: cpu \(cpu) has no redistributor") }
        // Awake: ProcessorSleep off, and ChildrenAsleep follows.
        device_write32(first + Register.waker, device_read32(first + Register.waker) & ~2)
        var looks = 1_000_000
        while device_read32(first + Register.waker) & 4 != 0, looks > 0 { looks -= 1 }
        let own = first + Register.privateFrame
        device_write32(own + Register.disable, .max)
        device_write32(own + Register.clearPending, .max)
        device_write32(own + Register.group, .max)
        for index: UInt64 in 0..<8 { device_write32(own + Register.priority + 4 * index, priorities) }
        waitWritten(first + Register.control, 1 << 3)
        cpuWords.value[cpu].interface.store(first, ordering: .relaxed)
        device_write32(own + Register.enable, 1 << stopSgi)

        // The system registers, at EL2 by its own name too, then every priority, one
        // group of them, end of interrupt in one step, and group 1 on.
        if isAtEL2 { arm64_write_icc_sre_el2(arm64_read_icc_sre_el2() | 9) }
        arm64_write_icc_sre(arm64_read_icc_sre() | 1)
        arm64_write_icc_pmr(0xf0)
        arm64_write_icc_bpr1(0)
        arm64_write_icc_ctlr(0)
        arm64_write_icc_igrpen1(1)
        cpuHasStarted(cpu)
    }

    static func setTimerInterrupt(_ ppi: UInt32) { timerPpi.store(ppi, ordering: .relaxed) }

    public static func claim(_ source: InterruptSource) -> InterruptEvent {
        if source.vector != 0 {
            // An FIQ: group 0, which is not ours. It is ended here, or it would come back.
            let other = arm64_read_icc_iar0()
            if other & 0xff_ffff < 1020 { arm64_write_icc_eoir0(other) }
            return .spurious
        }
        let number = UInt32(truncatingIfNeeded: arm64_read_icc_iar1() & 0xff_ffff)
        // What the handler reads is not read before the interrupt was taken.
        arm64_dsb_ish()
        if number >= 1020 && number < 1024 { return .spurious }
        if number == stopSgi { return .interCpu(kinds: takeKinds()) }
        if number == timerPpi.load(ordering: .relaxed) {
            // The line stays up while the time is passed.
            ArmTimer.turnOff()
            return .timer
        }
        return .line(number)
    }

    public static func finish(_ event: InterruptEvent) {
        switch event {
        case .line(let number): arm64_write_icc_eoir1(UInt64(number))
        case .timer: arm64_write_icc_eoir1(UInt64(timerPpi.load(ordering: .relaxed)))
        case .interCpu: arm64_write_icc_eoir1(UInt64(stopSgi))
        case .spurious: break  // 1020 to 1023 are never ended
        }
    }

    /// SGI 0 to the CPU of this affinity.
    private static func raise(_ cpu: HardwareId) {
        let id = cpu.rawValue
        let low = id & 0xff
        let value: UInt64 = (id >> 32 & 0xff) << 48 | (low >> 4) << 44 | (id >> 16 & 0xff) << 32
            | UInt64(stopSgi) << 24 | (id >> 8 & 0xff) << 16 | 1 << (low & 15)
        // The accessor has `dsb ishst` first: the target sees what was written before.
        // QEMU does not check this.
        arm64_write_icc_sgi1r(value)
    }

    public static func send(_ kinds: UInt8, to cpu: HardwareId) {
        if post(kinds, to: cpu) { raise(cpu) }
    }

    /// An ordinary interrupt: a CPU that has interrupts masked takes it only afterwards.
    public static func sendStop(to cpu: HardwareId) { send(stopKind, to: cpu) }

    // MARK: A CPU's own lines

    private static var own: UInt64 {
        cpuWords.value[cpuHint()].interface.load(ordering: .relaxed)
    }

    /// Of SGIs and PPIs, at this CPU's redistributor.
    static func setPrivate(_ number: UInt32, isEnabled: Bool) {
        let first = own
        guard first != 0 else { return }
        device_write32(first + Register.privateFrame + (isEnabled ? Register.enable : Register.disable), 1 << number)
        if !isEnabled { waitWritten(first + Register.control, 1 << 3) }
        arm64_isb()
    }
}

/// The distributor. Lines 32 and up are the machine's. Those below are each CPU's own, and
/// `mask` and `unmask` change them for the CPU that calls.
public struct GicDistributor: InterruptLines, BitwiseCopyable {
    private let registers: UInt64
    public let count: UInt32

    private static let lock = RegisterLock()

    /// Every line of the machine's is masked, in group 1, and level.
    public init(registers: Address<KernelVirtual>) throws(Errno) {
        let base = registers.rawValue
        self.registers = base
        distributorBase.store(base, ordering: .relaxed)
        let type = device_read32(base + Register.type)
        guard type != 0xffff_ffff else { throw .ENXIO }
        count = min(32 * ((type & 31) + 1), 1020)
        let control = base + Register.control
        // The groups off. Affinity routing, once on, is never turned off.
        device_write32(control, device_read32(control) & ~3)
        waitWritten(control, 1 << 31)
        device_write32(control, device_read32(control) | 1 << 4)
        waitWritten(control, 1 << 31)
        for first in stride(from: UInt32(32), to: count, by: 32) {
            let word = UInt64(first / 8)
            device_write32(base + Register.disable + word, .max)
            device_write32(base + Register.clearPending + word, .max)
            device_write32(base + Register.group + word, .max)
        }
        for first in stride(from: UInt32(32), to: count, by: 4) { device_write32(base + Register.priority + UInt64(first), priorities) }
        for first in stride(from: UInt32(32), to: count, by: 16) { device_write32(base + Register.configuration + UInt64(first / 4), 0) }
        waitWritten(control, 1 << 31)
        // Group 1.
        device_write32(control, device_read32(control) | 1 << 1)
        waitWritten(control, 1 << 31)
    }

    public func configure(_ line: UInt32, _ trigger: InterruptTrigger, to cpu: HardwareId) throws(Errno) {
        guard line >= 32, line < count else { throw .ENXIO }
        mask(line)
        if trigger != .asIs {
            let at = registers + Register.configuration + UInt64(line / 16) * 4
            let bit: UInt32 = 2 << (2 * (line % 16))
            let isEdge = trigger != .levelHigh && trigger != .levelLow
            Self.lock.whileHeld {
                let value = device_read32(at)
                device_write32(at, isEdge ? value | bit : value & ~bit)
            }
        }
        // Aff3, and Aff2 to Aff0, where they are in MPIDR.
        device_write64(registers + Register.route + 8 * UInt64(line), cpu.rawValue & 0xff_00ff_ffff)
    }

    public func unmask(_ line: UInt32) {
        guard line >= 32 else { return Gic.setPrivate(line, isEnabled: true) }
        guard line < count else { return }
        // What the handler's owner wrote is seen before the line can arrive.
        device_barrier()
        device_write32(registers + Register.enable + UInt64(line / 32) * 4, 1 << (line % 32))
    }

    public func mask(_ line: UInt32) {
        guard line >= 32 else { return Gic.setPrivate(line, isEnabled: false) }
        guard line < count else { return }
        device_write32(registers + Register.disable + UInt64(line / 32) * 4, 1 << (line % 32))
        waitWritten(registers + Register.control, 1 << 31)
    }
}
#endif
