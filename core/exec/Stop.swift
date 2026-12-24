// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Machine
import Synchronization

// Stopping the other CPUs, for a panic or the debugger (docs/lld/threads.md, Between CPUs).
// No lock is taken and nothing is allocated, here or in anything that is called.

/// One bit for each CPU, in words that can be changed one at a time.
private struct AtomicCpuSet: ~Copyable {
    let w0: Atomic<UInt64>, w1: Atomic<UInt64>, w2: Atomic<UInt64>, w3: Atomic<UInt64>

    /// Always inlined: only then is a global one plain data.
    @inline(__always) init() {
        w0 = Atomic(0)
        w1 = Atomic(0)
        w2 = Atomic(0)
        w3 = Atomic(0)
    }

    func insert(_ cpu: UInt32) {
        let bit: UInt64 = 1 << UInt64(cpu & 63)
        // Releasing: whoever sees the bit sees what the CPU noted before it.
        switch cpu >> 6 {
        case 0: w0.bitwiseOr(bit, ordering: .releasing)
        case 1: w1.bitwiseOr(bit, ordering: .releasing)
        case 2: w2.bitwiseOr(bit, ordering: .releasing)
        default: w3.bitwiseOr(bit, ordering: .releasing)
        }
    }

    var cpus: CpuSet {
        var words = InlineArray<4, UInt64>(repeating: 0)
        words[0] = w0.load(ordering: .acquiring)
        words[1] = w1.load(ordering: .acquiring)
        words[2] = w2.load(ordering: .acquiring)
        words[3] = w3.load(ordering: .acquiring)
        return CpuSet(words: words)
    }

    func remove(_ cpu: UInt32) {
        let others = ~(1 << UInt64(cpu & 63) as UInt64)
        // Releasing: whoever misses the bit sees what the CPU did before it.
        switch cpu >> 6 {
        case 0: w0.bitwiseAnd(others, ordering: .releasing)
        case 1: w1.bitwiseAnd(others, ordering: .releasing)
        case 2: w2.bitwiseAnd(others, ordering: .releasing)
        default: w3.bitwiseAnd(others, ordering: .releasing)
        }
    }
}

/// The word that says *go on*: odd while the CPUs are to be stopped. A stopped CPU waits
/// for it to change.
private let round = Atomic<UInt64>(0)
/// Those that stand. Each CPU adds and removes only itself, so none can be lost.
private let stopped = AtomicCpuSet()
/// Those that panicked after the first, and never go on.
private let stoppedForGood = AtomicCpuSet()
/// The CPU that panicked first, by our number plus one. 0: none has.
private let panicker = Atomic<UInt32>(0)
/// What each stopped CPU was running.
// Sound: a CPU writes its own word, and only before it says that it stopped.
nonisolated(unsafe) private var stoppedThreads = InlineArray<256, UInt64>(repeating: 0)

/// Notes where this CPU is, for whoever stops it.
private func note(_ cpu: UInt32, _ frame: UnsafeMutablePointer<TrapFrame>) {
    // Sound: only the address is kept.
    stoppedThreads[Int(cpu)] = unsafe UInt64(UInt(bitPattern: currentThread()))
    // Sound: the frame stays where it is while this CPU waits.
    unsafe setStoppedFrame(of: cpu, to: UInt(bitPattern: frame))
}

/// What `stopHere` does, from an NMI too. It returns at once when nobody wants this CPU to
/// stop any more: its interrupt came late, or the CPU sent it to itself.
func waitAsStopped(_ frame: inout TrapFrame) {
    // Acquiring: pairs with the change in `stopOthers` and `goOn`.
    let now = round.load(ordering: .acquiring)
    guard now & 1 != 0 else { return }
    let cpu = cpuHint()
    withUnsafeMutablePointer(to: &frame) { frame in
        // Sound: the frame stays while this function waits.
        unsafe note(cpu, frame)
        stopped.insert(cpu)
        while round.load(ordering: .acquiring) == now { processor_pause() }
    }
    // Nothing was told to this CPU while it stood. QEMU cannot show a missing one.
    invalidateHere()
    stopped.remove(cpu)
}

/// The frame pointer and nothing else, for a CPU that no trap stopped.
func frameHere(_ framePointer: UInt64) -> TrapFrame {
    var frame = TrapFrame()
    #if arch(x86_64)
    frame.rbp = framePointer
    #elseif arch(arm64)
    frame.x.29 = framePointer
    #elseif arch(riscv64)
    frame.s.0 = framePointer
    #endif
    return frame
}

/// The CPU is the first to panic, or is in a panic already. A second CPU that panics does
/// not return: it waits as if it had been stopped.
public func beginPanic() -> Bool {
    let me = cpuHint()
    let (isFirst, first) = panicker.compareExchange(expected: 0, desired: me + 1, ordering: .acquiringAndReleasing)
    if isFirst { return true }
    if first == me + 1 { return false }
    var frame = frameHere(processor_frame())
    withUnsafeMutablePointer(to: &frame) { frame -> Never in
        // Sound: the frame stays, since this never returns.
        unsafe note(me, frame)
        stoppedForGood.insert(me)
        while true { processor_wait() }
    }
}

public func hasPanicked() -> Bool { panicker.load(ordering: .relaxed) != 0 }

var panickedCpu: UInt32? {
    let first = panicker.load(ordering: .relaxed)
    return first == 0 ? nil : first - 1
}

/// Those that have stopped, and said so.
var stoppedCpus: CpuSet {
    var cpus = stopped.cpus
    stoppedForGood.cpus.forEach { cpus.insert($0) }
    return cpus
}

func threadOfStopped(_ cpu: UInt32) -> UInt64 { stoppedThreads[Int(cpu)] }

extension Platform {
    fileprivate var graphCpus: Int { machine.graph.cpus().count }
}

/// The CPUs that the machine has, or one before `platform` has started.
var machineCpuCount: Int {
    platform.isStarted ? min(platform.value.graphCpus, CpuSet.capacity) : 1
}

/// Whether the CPU can be sent an interrupt, which one that has not started cannot.
func isRunning(_ cpu: UInt32) -> Bool {
    guard platform.isStarted, let id = platform.value.hardwareId(ofCpu: Int(cpu)) else { return false }
    return canInterrupt(id)
}

/// Stops every other CPU that can be interrupted, and waits at most a second for them.
/// Returns those that did not answer. Interrupts are masked on this CPU.
func stopOthers() -> CpuSet {
    let now = round.load(ordering: .acquiring)
    if now & 1 == 0 {
        // Who else starts a round at the same time starts the same one.
        _ = round.compareExchange(expected: now, desired: now + 1, ordering: .acquiringAndReleasing)
    }
    setShootDownsAlone(true)
    guard platform.isStarted else { return CpuSet() }
    let me = cpuHint()
    var asked = CpuSet()
    // Also a CPU whose bit is there: it may come late from an earlier round, and be leaving.
    let done = stoppedForGood.cpus
    for cpu in 0..<UInt32(machineCpuCount) where cpu != me && !done.contains(cpu) && isRunning(cpu) {
        platform.value.sendStop(to: Int(cpu))
        asked.insert(cpu)
    }
    let start = platform.value.now()
    var missing = asked
    while !missing.isEmpty && platform.value.now() &- start < platform.value.frequency {
        processor_pause()
        let answered = stoppedCpus
        asked.forEach { if answered.contains($0) { missing.remove($0) } }
    }
    return missing
}

/// Lets the CPUs that `stopOthers` stopped go on. Each first drops all that it has cached.
func goOn() {
    setShootDownsAlone(false)
    let now = round.load(ordering: .relaxed)
    // Releasing: pairs with the wait.
    guard now & 1 != 0 else { return }
    round.store(now + 1, ordering: .releasing)
    // Until all have left, so that none of them counts as stopped in the next round.
    guard platform.isStarted else { return }
    let start = platform.value.now()
    while !stopped.cpus.isEmpty && platform.value.now() &- start < platform.value.frequency { processor_pause() }
}

/// The report of a panic is written: stops the others, writes the dump, and enters the
/// debugger where the boot asked for it.
public func panicReported() {
    var frame = frameHere(processor_frame())
    withUnsafeMutablePointer(to: &frame) { frame in
        let me = cpuHint()
        // Sound: the frame stays until the machine is stopped, which is after all that reads it.
        unsafe note(me, frame)
        let missing = stopOthers()
        missing.forEach { cpu in
            var line = ConsoleLine()
            line.add("KaneBSD: CPU ")
            line.add(decimal: UInt64(cpu))
            line.add(" did not stop\n")
            line.write()
        }
        writeDump(missing: missing)
        if isDebuggerWanted { runDebugger(afterPanic: true) }
    }
}
