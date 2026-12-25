// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Synchronization

// The ways a kernel ends, on purpose. `./kb test` asks for one with `kane.test` in
// loader.conf, and reads what the panic says.

/// How much the overrun writes: its 16 bytes, and the guard above them. More would damage
/// the saved frame pointer on arm64, and end the backtrace there. Read at run time, so that
/// the compiler does not see that it is too much.
private let overrunLength = Atomic<Int>(24)

@inline(never) private func panicOnPurpose(_ number: Int) {
    panic("test: a panic on purpose, number \(number)")
}

@inline(never) private func overrunStack() {
    var buffer = InlineArray<16, UInt8>(repeating: 0)
    let length = overrunLength.load(ordering: .relaxed)
    withUnsafeMutableBytes(of: &buffer) { bytes in
        // Sound: it is not, past the buffer's 16 bytes, and that is the test: the stack check
        // must catch what is written there.
        let base = bytes.baseAddress!
        for index in 0..<length { unsafe base.storeBytes(of: 0x41, toByteOffset: index, as: UInt8.self) }
    }
    // The buffer is used, so the writes stay.
    log("  overran a buffer, \(buffer[0])")
}

private let outOfRange = Atomic<Int>(16)

/// One of Swift's own checks: a trap instruction, and so a panic once there are vectors.
@inline(never) private func breakSwiftRule() {
    let few = InlineArray<16, UInt8>(repeating: 1)
    log("  read \(few[outOfRange.load(ordering: .relaxed)])")
}

/// Never reached. The compiler does not know that.
private let deepest = Atomic<Int>(.max)

/// Calls itself until the stack ends. The buffer and the last line keep each call's frame.
@inline(never) private func overflowStack(_ depth: Int) -> Int {
    var buffer = InlineArray<64, UInt64>(repeating: UInt64(depth))
    if depth == deepest.load(ordering: .relaxed) { return 0 }
    let below = overflowStack(depth + 1)
    buffer[below & 63] = 1
    return Int(buffer[depth & 63]) + below
}

/// Two spin locks in the wrong order.
@inline(never) private func breakRanks(_ context: inout Sleepable) {
    let process = SpinLock(0, rank: .process), tree = SpinLock(0, rank: .processTree)
    process.withLock(&context) { _, spinning in
        tree.withLock(&spinning) { _, _ in log("  took the tree's lock under a process's") }
    }
}

/// Two locks that sleep in the wrong order, though nobody else wants them.
@inline(never) private func breakOrder(_ context: inout Sleepable) {
    let map = SharedLock(0, reason: "map", order: .spaceMap), vnode = SharedLock(0, reason: "vnode", order: .vnode)
    map.withShared(&context) { _, context in
        vnode.withShared(&context) { _, _ in log("  waited for a vnode with a map held") }
    }
}

/// The debugger is entered without a panic, and left with `c`.
@inline(never) private func breakIntoDebugger() {
    debugBreak()
    log("  went on after the debugger")
}

/// The overflow is on a thread of its own, whose name the panic must say, and whose stack the
/// backtrace must walk.
private struct Overflower: ThreadBody {
    struct Nothing: Counted, ~Copyable {
        let references = RefCount()
    }
    static func run(_ object: consuming Ref<Nothing>, _ context: inout Sleepable) { log("  \(overflowStack(0))") }
}

private func overflowOnThread(_ context: inout Sleepable) {
    guard let nothing = Ref(Overflower.Nothing()) else { panic("no memory") }
    do throws(Errno) {
        try spawn(Overflower.self, nothing, "overflower", priority: 120, &context).join(&context)
    } catch {
        panic("spawn: \(error)")
    }
}

// MARK: The other CPUs

/// What the threads that keep the other CPUs busy are told.
private struct Busy: Counted, ~Copyable {
    let references = RefCount()
    let running = Atomic<Int>(0)
    let isOver = Atomic<Bool>(false)
    /// Whether those on the second and third CPU are to panic, and how many are about to.
    let isToPanic = Atomic<Bool>(false)
    let panicking = Atomic<Int>(0)
}

@inline(never) private func spinForPanic(_ busy: borrowing Ref<Busy>) {
    let cpu = Int(cpuHint())
    busy.object.running.wrappingAdd(1, ordering: .relaxed)
    while !busy.object.isOver.load(ordering: .relaxed) {
        if busy.object.isToPanic.load(ordering: .relaxed) && (cpu == 1 || cpu == 2) {
            busy.object.panicking.wrappingAdd(1, ordering: .relaxed)
            while busy.object.panicking.load(ordering: .relaxed) < 2 { processor_pause() }
            panic("test: two CPUs panic at once")
        }
        processor_pause()
    }
}

private enum Spinner: ThreadBody {
    static func run(_ busy: consuming Ref<Busy>, _ context: inout Sleepable) { spinForPanic(busy) }
}

private func nap(_ context: inout Sleepable) {
    sleepThread(until: platform.value.now() + platform.value.frequency / 100, &context)
}

private enum Way {
    case two, panic, stack, trap, overflow, locked, `break`, nested, rank, order
}

private func way(_ loader: borrowing LoaderMetadata) -> Way? {
    if loader.isSet("kane.test", to: "two") { return .two }
    if loader.isSet("kane.test", to: "panic") { return .panic }
    if loader.isSet("kane.test", to: "stack") { return .stack }
    if loader.isSet("kane.test", to: "trap") { return .trap }
    if loader.isSet("kane.test", to: "overflow") { return .overflow }
    if loader.isSet("kane.test", to: "locked") { return .locked }
    if loader.isSet("kane.test", to: "break") { return .break }
    if loader.isSet("kane.test", to: "nested") { return .nested }
    if loader.isSet("kane.test", to: "rank") { return .rank }
    if loader.isSet("kane.test", to: "order") { return .order }
    return nil
}

/// Ends the kernel that way, with a thread spinning on each other CPU.
private func withBusyCpus(_ busy: borrowing Ref<Busy>, from index: Int, _ way: Way, _ context: inout Sleepable) {
    if index < usableCpus() {
        do throws(Errno) {
            // Less urgent than this thread, so that it does not push it off a CPU.
            let cpu = usableCpu(index)
            let thread = try spawn(Spinner.self, busy.share(), ThreadName("spinner", cpu), priority: 130,
                                   on: .cpu(cpu), &context)
            withBusyCpus(busy, from: index + 1, way, &context)
            thread.join(&context)
        } catch {
            panic("spawn: \(error)")
        }
        return
    }
    // Sleeping, this thread leaves any other CPU to its spinner, and wakes on the boot CPU,
    // which alone is idle.
    repeat { nap(&context) } while busy.object.running.load(ordering: .relaxed) < usableCpus() - 1
    endKernel(way, busy, &context)
    busy.object.isOver.store(true, ordering: .relaxed)
}

func panicForTest(_ loader: borrowing LoaderMetadata, _ context: inout Sleepable) {
    guard let way = way(loader) else { return }
    guard let busy = Ref(Busy()) else { panic("no memory") }
    withBusyCpus(busy, from: 1, way, &context)
}

private func endKernel(_ way: Way, _ busy: borrowing Ref<Busy>, _ context: inout Sleepable) {
    switch way {
    case .two:
        busy.object.isToPanic.store(true, ordering: .relaxed)
        while true { processor_pause() }
    case .panic:
        // Meanwhile the reaper runs and goes to sleep, so the dump has a thread that switched.
        sleepThread(until: platform.value.now() + platform.value.frequency / 100, &context)
        panicOnPurpose(42)
    case .stack: overrunStack()
    case .trap: breakSwiftRule()
    case .overflow: overflowOnThread(&context)
    case .locked: Console.whileHeld { panic("test: a panic with the console lock held") }
    case .break: breakIntoDebugger()
    case .rank: breakRanks(&context)
    case .order: breakOrder(&context)
    case .nested:
        _ = panic_begins()
        panic("test: not shown")
    }
}
