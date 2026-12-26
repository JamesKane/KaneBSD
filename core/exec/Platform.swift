// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Machine
import Synchronization

// Takes the machine graph, picks the blocks that can be run, starts them in the graph's
// order, and connects the trap handlers to them (docs/lld/machine-graph.md, From a block to
// running hardware).

#if arch(x86_64)
private typealias Cpu = LocalApic
private typealias CpuTimer = ApicTimer
private typealias CpuCounter = Tsc
private typealias Lines = IoApic
private var isa: Isa { .amd64 }
#elseif arch(arm64)
private typealias Cpu = Gic
private typealias CpuTimer = ArmTimer
private typealias CpuCounter = ArmCounter
private typealias Lines = GicDistributor
private var isa: Isa { .arm64 }
#elseif arch(riscv64)
private typealias Cpu = Hart
private typealias CpuTimer = SbiTimer
private typealias CpuCounter = TimeCounter
private typealias Lines = Plic
private var isa: Isa { .riscv64 }
#endif

/// What `Platform` needs of the memory code: firmware's bytes, and device registers.
public protocol DeviceMemory: FirmwareMemory, ~Copyable {
    /// Maps these registers as a device, for good, and returns their address.
    borrowing func map(_ range: PhysicalRange) throws(Errno) -> Address<KernelVirtual>
}

/// The machine's memory and registers, once the final table is in use.
public struct KernelDevices: DeviceMemory {
    public init() {}

    private func map(_ range: PhysicalRange, _ type: MemoryType) throws(Errno) -> Address<KernelVirtual> {
        try withInterruptsMasked { (masked: inout Masked) throws(Errno) in
            let mapping = try Mapping.device(range, type, &masked)
            let start = mapping.start
            mapping.leak()
            return start
        }
    }

    public borrowing func map(_ range: PhysicalRange) throws(Errno) -> Address<KernelVirtual> { try map(range, .device) }

    /// Through the direct map. Firmware may also have put a table in memory that its map
    /// does not call RAM, and that is mapped for good.
    @_lifetime(borrow self)
    public borrowing func bytes(at address: Address<Physical>, count: Int) -> RawSpan? {
        guard address.rawValue != 0, count > 0, !address.rawValue.addingReportingOverflow(UInt64(count)).overflow else { return nil }
        let range = PhysicalRange(base: address, size: UInt64(count))
        let start: Address<KernelVirtual>
        if directMapHolds(range) {
            start = directMapped(address)
        } else {
            do throws(Errno) { start = try map(range, .normal) } catch { return nil }
        }
        // Sound: mapped for good, and firmware's tables are in no memory that is given out.
        let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(start.rawValue))!, byteCount: count)
        // Sound: it stays.
        return unsafe _overrideLifetime(span, borrowing: self)
    }
}

/// What a line's handler is. It runs with interrupts masked.
public typealias LineHandler = @convention(thin) (inout InInterrupt) -> Void

/// How many of each there have been, since the start.
public struct PlatformCounts: Sendable {
    public let timers: UInt64
    /// The counter as the last timer interrupt was taken.
    public let lastTimerAt: UInt64
    public let lastTimerCpu: UInt32
    public let interCpu: UInt64
    /// Of the last one.
    public let lastKinds: UInt8
    public let lastInterCpu: UInt32
    public let lines: UInt64
    /// On a line that nobody has, which is then masked.
    public let strays: UInt64
    /// Lines that were masked for interrupting without end.
    public let storms: UInt64
    public let spurious: UInt64
    public let nonMaskable: UInt64
    public let lastNonMaskableCpu: UInt32
}

private let timers = Atomic<UInt64>(0)
private let lastTimerAt = Atomic<UInt64>(0)
private let lastTimerCpu = Atomic<UInt32>(0)
private let interCpus = Atomic<UInt64>(0)
private let lastKinds = Atomic<UInt8>(0)
private let lastInterCpu = Atomic<UInt32>(0)
private let lineInterrupts = Atomic<UInt64>(0)
private let strays = Atomic<UInt64>(0)
private let storms = Atomic<UInt64>(0)
private let spurious = Atomic<UInt64>(0)
private let nonMaskables = Atomic<UInt64>(0)
private let lastNonMaskableCpu = Atomic<UInt32>(0)

public func platformCounts() -> PlatformCounts {
    // Acquiring: each count is stored after what it counts.
    PlatformCounts(timers: timers.load(ordering: .acquiring), lastTimerAt: lastTimerAt.load(ordering: .relaxed),
                   lastTimerCpu: lastTimerCpu.load(ordering: .relaxed), interCpu: interCpus.load(ordering: .acquiring),
                   lastKinds: lastKinds.load(ordering: .relaxed), lastInterCpu: lastInterCpu.load(ordering: .relaxed),
                   lines: lineInterrupts.load(ordering: .acquiring), strays: strays.load(ordering: .relaxed),
                   storms: storms.load(ordering: .relaxed), spurious: spurious.load(ordering: .relaxed),
                   nonMaskable: nonMaskables.load(ordering: .acquiring),
                   lastNonMaskableCpu: lastNonMaskableCpu.load(ordering: .relaxed))
}

// MARK: The table from line to handler

/// This many interrupts of one line within a second are a storm. A UART at 115200 baud
/// raises fewer, even one for each byte.
private var stormLimit: UInt32 { 20_000 }

private struct LineEntry: BitwiseCopyable {
    var line: UInt32
    var handler: LineHandler?
    var since: UInt64
    var count: UInt32
}

private var lineSlots: Int { 8 }
/// An entry is changed only while its line is masked. Its counts are those of the CPU that
/// the line goes to.
// Sound: as above: one writer at a time.
nonisolated(unsafe) private var lineTable = InlineArray<8, LineEntry>(repeating: LineEntry(line: .max, handler: nil, since: 0, count: 0))

private func slot(of line: UInt32) -> Int? {
    for index in 0..<lineSlots where lineTable[index].line == line { return index }
    return nil
}

// MARK: The platform

/// The machine, and what of it runs. It does not change once it has started.
public struct Platform: ~Copyable {
    public let machine: Resolved
    private var controllers: InlineArray<8, Lines?>
    /// The UART of the console, when the description names one that could be started.
    public private(set) var console: Uart?
    /// Its line, when it has one.
    public private(set) var consoleLine: UInt32?
    #if arch(x86_64)
    /// The clocks of a known rate that the machine has: the HPET, and the power-management
    /// timer.
    public private(set) var references: InlineArray<2, ReferenceClock?>
    #endif

    fileprivate init(_ machine: consuming Resolved) {
        self.machine = machine
        controllers = InlineArray(repeating: nil)
        console = nil
        consoleLine = nil
        #if arch(x86_64)
        references = InlineArray(repeating: nil)
        #endif
    }

    // MARK: What the threads ask for

    /// The counter, in its own units.
    public func now() -> UInt64 { CpuCounter.read() }
    public var frequency: UInt64 { CpuCounter.frequency }

    /// This CPU's timer. The caller stays on its CPU. Nil turns it off.
    public func setTimer(at: UInt64?) { CpuTimer.set(at) }

    /// The CPU with our number `cpu`, which is its place in the graph's list.
    public borrowing func hardwareId(ofCpu cpu: Int) -> HardwareId? {
        let cpus = machine.graph.cpus()
        guard cpu >= 0, cpu < cpus.count, case .cpu(let description) = machine.graph.block(cpus[cpu]).kind else { return nil }
        return HardwareId(description.hardwareId)
    }

    /// Whether firmware says that the CPU never starts.
    public borrowing func isDisabled(cpu: Int) -> Bool {
        let cpus = machine.graph.cpus()
        return cpu >= 0 && cpu < cpus.count && machine.graph.block(cpus[cpu]).isDisabled
    }

    /// Nothing is sent to a CPU that has not started its interrupts.
    public borrowing func send(_ kind: InterCpu, to cpu: Int) {
        if let id = hardwareId(ofCpu: cpu) { Cpu.send(kind.rawValue, to: id) }
    }

    /// Only to a CPU that has started: one that was refused at its start has no table of
    /// vectors, and an NMI would reset the machine.
    public borrowing func sendStop(to cpu: Int) {
        if let id = hardwareId(ofCpu: cpu), canInterrupt(id) { Cpu.sendStop(to: id) }
    }

    public borrowing func startCpu(_ cpu: Int) throws(Errno) {
        guard let id = hardwareId(ofCpu: cpu) else { throw .EINVAL }
        try Arch.startCpu(id)
    }

    /// What an arriving CPU does for itself, with interrupts masked.
    public func startHere<C: StaysPut & ~Copyable>(_ context: inout C) {
        Cpu.startHere(&context)
        CpuTimer.startHere(&context)
    }

    // MARK: Lines

    private borrowing func controller(of line: UInt32) -> Lines? {
        for index in 0..<8 {
            guard let lines = controllers[index] else { return nil }
            #if arch(x86_64)
            if lines.has(line) { return lines }
            #else
            return lines
            #endif
        }
        return nil
    }

    public borrowing func mask(_ line: UInt32) { controller(of: line)?.mask(line) }
    public borrowing func unmask(_ line: UInt32) { controller(of: line)?.unmask(line) }

    /// Who handles the line, and returns who did. Only while it is masked. `ENOSPC` when
    /// the table is full.
    @discardableResult
    public func handle(_ line: UInt32, by handler: LineHandler?) throws(Errno) -> LineHandler? {
        guard let index = slot(of: line) ?? slot(of: .max) else { throw .ENOSPC }
        let old = lineTable[index].line == line ? lineTable[index].handler : nil
        lineTable[index] = LineEntry(line: line, handler: handler, since: 0, count: 0)
        return old
    }

    fileprivate borrowing func dispatch(_ line: UInt32, _ context: inout InInterrupt) {
        guard let index = slot(of: line), let handler = lineTable[index].handler else {
            mask(line)
            let before = strays.wrappingAdd(1, ordering: .relaxed).oldValue
            if before < 8 { log("platform: an interrupt on line \(line), which nobody has") }
            return
        }
        handler(&context)
        let now = CpuCounter.read()
        if now &- lineTable[index].since > CpuCounter.frequency {
            lineTable[index].since = now
            lineTable[index].count = 0
        }
        lineTable[index].count += 1
        if lineTable[index].count >= stormLimit {
            mask(line)
            lineTable[index].count = 0
            storms.wrappingAdd(1, ordering: .relaxed)
            log("platform: line \(line) interrupts without end, and is masked")
        }
    }

    // MARK: Starting

    private borrowing func start(_ block: BlockId, _ driver: () throws(Errno) -> Void) {
        guard machine.states.begin(block, in: machine.graph) == .starting else { return }
        do throws(Errno) {
            try driver()
            machine.states.started(block)
        } catch {
            machine.states.failed(block, error)
            log("platform: \(machine.graph.name(machine.graph.block(block).name)) failed: \(error)")
        }
    }

    /// The registers of the block's range `index`, mapped.
    private borrowing func registers<Memory: DeviceMemory & ~Copyable>(
        of block: BlockId, _ index: Int, _ memory: borrowing Memory) throws(Errno) -> (at: Address<KernelVirtual>, size: UInt64) {
        let ranges = machine.graph.ranges(of: block)
        guard index < ranges.count, case .memory(let range) = ranges[index].range else { throw .ENXIO }
        return (try memory.map(range), range.size)
    }

    /// Our numbers, and what the drivers keep for each.
    private borrowing func prepareCpus() throws(Errno) {
        let cpus = machine.graph.cpus()
        var words = try CpuWords(capacity: min(cpus.count, CpuSet.capacity))
        for index in 0..<min(cpus.count, CpuSet.capacity) {
            guard case .cpu(let cpu) = machine.graph.block(cpus[index]).kind else { throw .ENXIO }
            var context: Int?
            var pins: UInt8 = 0
            #if arch(riscv64)
            context = plicContext(of: cpus[index])
            #elseif arch(x86_64)
            let nonMaskable = machine.graph.nonMaskable()
            for entry in 0..<nonMaskable.count {
                guard case .pin(let firmwareId, let pin, let trigger) = nonMaskable[entry], pin < 2,
                      firmwareId == nil || firmwareId == cpu.firmwareId else { continue }
                pins |= 1 << pin
                if trigger == .levelLow || trigger == .edgeFalling { pins |= 4 << pin }
            }
            #endif
            try words.add(hardwareId: cpu.hardwareId, context: context, pins: pins)
        }
        try cpuWords.start(words)
    }

    #if arch(riscv64)
    /// The position of the hart's entry for its external interrupt in the PLIC's edges.
    private borrowing func plicContext(of cpu: BlockId) -> Int? {
        for place in 0..<machine.graph.count {
            let id = BlockId(UInt16(place))
            guard case .interruptController(.plic) = machine.graph.block(id).kind else { continue }
            let edges = machine.graph.edges(of: id)
            for index in 0..<edges.count {
                // 9: the supervisor's external interrupt.
                guard case .interrupt(let spec) = edges[index].kind, spec.number == 9,
                      machine.graph.parent(of: edges[index].to) == cpu else { continue }
                return Int(edges[index].index)
            }
        }
        return nil
    }
    #endif

    private mutating func add(_ lines: Lines) throws(Errno) {
        for index in 0..<8 where controllers[index] == nil {
            controllers[index] = lines
            return
        }
        throw .ENOSPC
    }

    /// The controllers and the peers, and then the boot CPU's own side.
    fileprivate mutating func startControllers<Memory: DeviceMemory & ~Copyable>(_ memory: borrowing Memory)
        throws(Errno) {
        try prepareCpus()
        #if arch(x86_64)
        if machine.graph.hasLegacyControllers { LocalApic.maskOldControllers() }
        #endif
        for index in 0..<machine.order.count {
            let id = machine.order.block(index)
            switch machine.graph.block(id).kind {
            case .interruptController(let kind):
                switch kind {
                #if arch(x86_64)
                case .localApic:
                    start(id) { () throws(Errno) in
                        try LocalApic.prepare(registers: registers(of: id, 0, memory).at)
                        withInterruptsMasked { LocalApic.startHere(&$0) }
                    }
                case .ioApic(let base):
                    var lines: IoApic?
                    start(id) { () throws(Errno) in lines = try IoApic(registers: registers(of: id, 0, memory).at, base: base) }
                    if let lines { try add(lines) }
                #elseif arch(arm64)
                case .gicV3:
                    var lines: GicDistributor?
                    start(id) { () throws(Errno) in
                        lines = try GicDistributor(registers: registers(of: id, 0, memory).at)
                        var mapped = InlineArray<8, (UInt64, UInt64)>(repeating: (0, 0))
                        let count = machine.graph.ranges(of: id).count - 1
                        guard count >= 1, count <= 8 else { throw .EOPNOTSUPP }
                        for index in 0..<count {
                            let range = try registers(of: id, index + 1, memory)
                            mapped[index] = (range.at.rawValue, range.size)
                        }
                        try Gic.prepare(redistributors: count) { (Address(mapped[$0].0), mapped[$0].1) }
                        withInterruptsMasked { Gic.startHere(&$0) }
                        guard hardwareId(ofCpu: 0).map(canInterrupt) == true else { throw .ENXIO }
                    }
                    if let lines { try add(lines) }
                #elseif arch(riscv64)
                // A hart's own side is started by the hart, below and as it arrives.
                case .riscvCpu: start(id) { () throws(Errno) in }
                case .plic:
                    var lines: Plic?
                    start(id) { () throws(Errno) in lines = Plic(registers: try registers(of: id, 0, memory).at) }
                    if let lines { try add(lines) }
                #endif
                default: machine.states.noDriver(id)
                }
            case .peer(let kind):
                start(id) { () throws(Errno) in
                    #if arch(arm64)
                    // At EL2 the firmware is reached by `smc`, whatever it says.
                    if case .psci(let call) = kind { usePsci(cpu_read_currentel() >> 2 == 2 || call == .smc ? .smc : .hvc) }
                    #endif
                }
            default: break
            }
        }
        #if arch(riscv64)
        withInterruptsMasked { Hart.startHere(&$0) }
        #elseif arch(x86_64)
        guard LocalApic.isPrepared else { throw .ENXIO }
        let nonMaskable = machine.graph.nonMaskable()
        for index in 0..<nonMaskable.count {
            guard case .line(let line, let trigger) = nonMaskable[index], let lines = controller(of: line),
                  let boot = hardwareId(ofCpu: 0) else { continue }
            try lines.configureNonMaskable(line, Self.trigger(trigger), to: boot)
        }
        #endif
    }

    fileprivate mutating func startCounter<Memory: DeviceMemory & ~Copyable>(_ memory: borrowing Memory)
        throws(Errno) {
        #if arch(x86_64)
        for place in 0..<machine.graph.count {
            let id = BlockId(UInt16(place))
            var reference: ReferenceClock?
            var slot = 0
            switch machine.graph.block(id).kind {
            case .timer(.hpet):
                start(id) { () throws(Errno) in reference = .hpet(try registers(of: id, 0, memory).at) }
            case .timer(.acpiPowerManagement(let isWide)):
                slot = 1
                start(id) { () throws(Errno) in
                    let ranges = machine.graph.ranges(of: id)
                    if ranges.count > 0, case .ports(let port, _) = ranges[0].range {
                        reference = .powerTimerPort(port, isWide: isWide)
                    } else {
                        reference = .powerTimerMemory(try registers(of: id, 0, memory).at, isWide: isWide)
                    }
                }
            default: continue
            }
            if let reference { references[slot] = reference }
        }
        try Tsc.start(references[0] ?? references[1])
        #elseif arch(arm64)
        try ArmCounter.start(machine.graph.clocks.armTimer)
        #elseif arch(riscv64)
        try TimeCounter.start(machine.graph.clocks.timebase)
        #endif
    }

    /// The boot CPU's timer. `ENXIO` when the machine has none that runs.
    fileprivate borrowing func startTimer() throws(Errno) {
        var isStarted = false
        for index in 0..<machine.order.count {
            let id = machine.order.block(index)
            guard case .timer(let kind) = machine.graph.block(id).kind else { continue }
            switch kind {
            #if arch(x86_64)
            case .localApic: start(id) { () throws(Errno) in withInterruptsMasked { ApicTimer.startHere(&$0) } }
            #elseif arch(arm64)
            case .armGeneric:
                start(id) { () throws(Errno) in
                    let isEL2 = cpu_read_currentel() >> 2 == 2
                    guard let ppi = timerLine(of: id, isEL2 ? "hyp-phys" : "virt") else { throw .ENXIO }
                    ArmTimer.prepare(interrupt: ppi, isEL2Physical: isEL2)
                    withInterruptsMasked { ArmTimer.startHere(&$0) }
                }
            #elseif arch(riscv64)
            case .riscvSbi:
                start(id) { () throws(Errno) in
                    SbiTimer.prepare(sstc: haveAllHarts(.sstc))
                    withInterruptsMasked { SbiTimer.startHere(&$0) }
                }
            #endif
            default: continue
            }
            if machine.states.state(of: id) == .started { isStarted = true }
        }
        guard isStarted else { throw .ENXIO }
    }

    #if arch(arm64)
    private borrowing func timerLine(of timer: BlockId, _ name: StaticString) -> UInt32? {
        let edges = machine.graph.edges(of: timer)
        for index in 0..<edges.count {
            let edge = edges[index]
            guard case .interrupt(let spec) = edge.kind, machine.graph.name(edge.name).matches(name),
                  machine.states.isConnected(edge, from: timer, in: machine.graph) else { continue }
            return spec.number
        }
        return nil
    }
    #elseif arch(riscv64)
    private borrowing func haveAllHarts(_ features: RiscvFeatures) -> Bool {
        let cpus = machine.graph.cpus()
        for index in 0..<cpus.count {
            let block = machine.graph.block(cpus[index])
            if !block.isDisabled, case .cpu(let cpu) = block.kind, !cpu.features.contains(features) { return false }
        }
        return true
    }
    #endif

    private static func trigger(_ trigger: Trigger) -> InterruptTrigger {
        switch trigger {
        case .edgeRising: .edgeRising
        case .edgeFalling: .edgeFalling
        case .edgeBoth: .edgeBoth
        case .levelHigh: .levelHigh
        case .levelLow: .levelLow
        case .asIs: .asIs
        }
    }

    /// The console's UART, and its line. Everything else that has no driver says so.
    fileprivate mutating func startConsole<Memory: DeviceMemory & ~Copyable>(_ memory: borrowing Memory) {
        if let id = machine.graph.console, case .uart(let kind) = machine.graph.block(id).kind {
            var uart: Uart?
            start(id) { () throws(Errno) in
                let ranges = machine.graph.ranges(of: id)
                var found: Uart?
                #if arch(x86_64)
                if ranges.count > 0, case .ports(let port, _) = ranges[0].range, case .ns16550 = kind {
                    found = .ns16550(port: port)
                }
                #endif
                if found == nil {
                    let at = try registers(of: id, 0, memory).at
                    found = switch kind {
                    case .pl011: .pl011(registers: at)
                    case .ns16550(let stride, let width): .ns16550(registers: at, stride: stride, width: width)
                    }
                }
                guard let found else { throw .ENXIO }
                found.takeOver()
                try useConsole(found)
                uart = found
            }
            console = uart
            if let uart { connectConsole(id, uart) }
        }
        for place in 0..<machine.graph.count {
            let id = BlockId(UInt16(place))
            switch machine.graph.block(id).kind {
            case .cpu, .bus: break
            default: machine.states.noDriver(id)
            }
        }
    }

    private mutating func connectConsole(_ id: BlockId, _ uart: Uart) {
        let edges = machine.graph.edges(of: id)
        for index in 0..<edges.count {
            let edge = edges[index]
            guard case .interrupt(let spec) = edge.kind, machine.states.isConnected(edge, from: id, in: machine.graph),
                  let lines = controller(of: spec.number), let boot = hardwareId(ofCpu: 0) else { continue }
            do throws(Errno) {
                try lines.configure(spec.number, Self.trigger(spec.trigger), to: boot)
                try handle(spec.number, by: consoleInterrupt)
            } catch {
                return log("platform: the console has no interrupt: \(error)")
            }
            consoleLine = spec.number
            lines.unmask(spec.number)
            uart.setInterrupts(receive: true, transmit: false)
            return
        }
    }
}

public let platform = Late<Platform>()

/// What has arrived goes to the console's ring (`ConsoleInput.swift`); before its terminal
/// has started, it is dropped. The debugger reads the UART itself, with the machine stopped.
/// The transmitter's interrupt is for the test at boot, and happens once.
private func consoleInterrupt(_ context: inout InInterrupt) {
    guard platform.isStarted, let console = platform.value.console else { return }
    while let byte = console.readByte() { receiveConsoleByte(byte, &context) }
    console.setInterrupts(receive: true, transmit: false)
    console.acknowledge()
}

// MARK: The description

/// Reads what firmware says of the machine, on the boot CPU. A description that the machine
/// cannot run by is a panic.
public func describeMachine<Memory: DeviceMemory & ~Copyable>(
    _ loader: borrowing LoaderMetadata, _ memory: borrowing Memory) throws(Errno) -> Resolved {
    #if arch(x86_64)
    let boot = UInt64(amd64_apic_id())
    #elseif arch(arm64)
    let boot = arm64_read_mpidr() & 0xff_00ff_ffff
    #elseif arch(riscv64)
    guard let hart = loader.bootHart() else { throw .ENXIO }
    let boot = hart.rawValue
    #endif
    let rsdp = loader.number(of: "acpi.rsdp").map { Address<Physical>($0) }
    #if arch(x86_64)
    let machine = try resolveMachine(isa: isa, bootCpu: boot, rsdp: rsdp, console: loader.setting("hw.uart.console"),
                                     order: loader.setting("kern.cfg.order"), deviceTree: RawSpan(),
                                     memory: memory)
    #else
    let machine = try resolveMachine(isa: isa, bootCpu: boot, rsdp: rsdp, console: loader.setting("hw.uart.console"),
                                     order: loader.setting("kern.cfg.order"), deviceTree: loader.deviceTree(),
                                     memory: memory)
    #endif
    for index in 0..<machine.faults.count {
        let fault = machine.faults[index]
        if let block = fault.block {
            log("machine: \(fault.kind.text): \(machine.graph.name(machine.graph.block(block).name))")
        } else {
            log("machine: \(fault.kind.text)")
        }
    }
    if machine.faults.isFatal { panic("the machine cannot run") }
    return machine
}

/// Starts the controllers, the counter, the boot CPU's timer and the console, in this order.
/// Interrupts stay masked. The caller connects the trap handlers to `platformInterrupt` and
/// `platformNonMaskable`.
public func startPlatform<Memory: DeviceMemory & ~Copyable>(
    _ machine: consuming Resolved, _ memory: borrowing Memory) throws(Errno) {
    var made = Platform(machine)
    try made.startControllers(memory)
    try made.startCounter(memory)
    try made.startTimer()
    made.startConsole(memory)
    try platform.start(made)
}

// MARK: The trap handlers' side

/// An interrupt, once the platform has started.
public func platformInterrupt(_ source: InterruptSource, _ frame: inout TrapFrame, _ context: inout InInterrupt) {
    let event = Cpu.claim(source)
    switch event {
    case .timer:
        lastTimerAt.store(CpuCounter.read(), ordering: .relaxed)
        lastTimerCpu.store(cpuId(&context), ordering: .relaxed)
        timers.wrappingAdd(1, ordering: .releasing)
        timerInterrupt(&context)
    case .interCpu(var kinds):
        if kinds & stopKind != 0 { kinds = kinds & ~stopKind | InterCpu.stop.rawValue }
        lastKinds.store(kinds, ordering: .relaxed)
        lastInterCpu.store(cpuId(&context), ordering: .relaxed)
        interCpus.wrappingAdd(1, ordering: .releasing)
        if kinds & InterCpu.stop.rawValue != 0 { stopHere(&frame) }
        interCpuInterrupt(InterCpuSet(rawValue: kinds), &context)
    case .line(let line):
        lineInterrupts.wrappingAdd(1, ordering: .releasing)
        if platform.isStarted { platform.value.dispatch(line, &context) }
    case .spurious:
        spurious.wrappingAdd(1, ordering: .relaxed)
    }
    Cpu.finish(event)
}

/// A non-maskable interrupt, once the platform has started. No lock, and no line logged.
public func platformNonMaskable(_ frame: inout TrapFrame) {
    #if arch(x86_64)
    let isStop = LocalApic.takeStop()
    #endif
    lastNonMaskableCpu.store(cpuHint(), ordering: .relaxed)
    nonMaskables.wrappingAdd(1, ordering: .releasing)
    #if arch(x86_64)
    if isStop { stopHere(&frame) }
    #endif
}
