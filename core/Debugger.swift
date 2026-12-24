// SPDX-License-Identifier: BSD-2-Clause
import Arch
#if hasFeature(Embedded)
import ArchC
import CFoundation
import Synchronization
#endif
import KernelFoundation

// The kernel's small debugger. It runs with the other CPUs stopped and interrupts masked,
// reads the console by polling and writes without its lock, and takes no lock that a
// stopped CPU may hold. The command parser and the walk of frames are compiled on the host
// too.

public enum DebugCommand: Equatable, Sendable {
    case empty, help, cpus, threads, zones, frames, dmesg, goOn, halt
    /// Of this CPU when none is named.
    case backtrace(cpu: UInt32?)
    case registers(cpu: UInt32?)
    case examine(address: UInt64, count: Int)
    case unknown
    /// A command with arguments that it does not take.
    case badArgument

    /// The most words that `x` shows at once.
    public static var examineLimit: Int { 512 }

    public static func parse(_ line: Span<UInt8>) -> DebugCommand {
        var at = 0
        /// The next word's start and end, or nil.
        func word() -> (Int, Int)? {
            while at < line.count && (line[at] == 0x20 || line[at] == 0x09) { at += 1 }
            let start = at
            while at < line.count && line[at] != 0x20 && line[at] != 0x09 { at += 1 }
            return at > start ? (start, at) : nil
        }
        func matches(_ found: (Int, Int), _ text: StaticString) -> Bool {
            guard found.1 - found.0 == text.utf8CodeUnitCount else { return false }
            for index in 0..<text.utf8CodeUnitCount {
                // Sound: a StaticString's pointer is to that many bytes.
                let expected = unsafe text.utf8Start[index]
                if line[found.0 + index] != expected { return false }
            }
            return true
        }
        /// Decimal, or "0x" and hexadecimal digits.
        func number(_ found: (Int, Int)) -> UInt64? {
            var index = found.0
            var base: UInt64 = 10
            if found.1 - index > 2 && line[index] == 0x30 && line[index + 1] | 0x20 == 0x78 {
                base = 16
                index += 2
            }
            var value: UInt64 = 0
            while index < found.1 {
                let digit: UInt64
                switch line[index] {
                case let c where c >= 0x30 && c <= 0x39: digit = UInt64(c - 0x30)
                case let c where c | 0x20 >= 0x61 && c | 0x20 <= 0x66: digit = UInt64(c | 0x20) - 0x61 + 10
                default: return nil
                }
                let (product, first) = value.multipliedReportingOverflow(by: base)
                let (sum, second) = product.addingReportingOverflow(digit)
                if digit >= base || first || second { return nil }
                value = sum
                index += 1
            }
            return value
        }

        guard let name = word() else { return .empty }
        let first = word()
        let second = first == nil ? nil : word()
        if second != nil && word() != nil { return .badArgument }

        func alone(_ command: DebugCommand) -> DebugCommand { first == nil ? command : .badArgument }
        /// An optional CPU number.
        func cpu(_ make: (UInt32?) -> DebugCommand) -> DebugCommand {
            guard second == nil else { return .badArgument }
            guard let first else { return make(nil) }
            guard let value = number(first), value < 256 else { return .badArgument }
            return make(UInt32(value))
        }
        if matches(name, "help") { return alone(.help) }
        if matches(name, "cpus") { return alone(.cpus) }
        if matches(name, "threads") { return alone(.threads) }
        if matches(name, "zones") { return alone(.zones) }
        if matches(name, "frames") { return alone(.frames) }
        if matches(name, "dmesg") { return alone(.dmesg) }
        if matches(name, "c") { return alone(.goOn) }
        if matches(name, "halt") { return alone(.halt) }
        if matches(name, "bt") { return cpu { .backtrace(cpu: $0) } }
        if matches(name, "regs") { return cpu { .registers(cpu: $0) } }
        if matches(name, "x") {
            guard let first, let address = number(first), address & 7 == 0 else { return .badArgument }
            var count: UInt64 = 1
            if let second {
                guard let value = number(second), value > 0, value <= UInt64(examineLimit) else { return .badArgument }
                count = value
            }
            return .examine(address: address, count: Int(count))
        }
        return .unknown
    }
}

/// Calls `body` with each return address that the frame pointers lead to, at most 64. `read`
/// gives the word at an address, or nil where there is none. A frame record of riscv64 is
/// below the frame pointer, and elsewhere at it.
///
/// The frames may be on two stacks, as after a trap on an emergency stack, so the chain need
/// not go up.
public func walkFrames(from framePointer: UInt64, recordIsBelow: Bool, read: (UInt64) -> UInt64?,
                       _ body: (UInt64) -> Void) {
    var frame = framePointer
    for _ in 0..<64 {
        guard frame != 0, frame & 7 == 0 else { return }
        let record = recordIsBelow ? frame &- 16 : frame
        guard let next = read(record), let address = read(record &+ 8), address != 0 else { return }
        body(address)
        guard next != frame else { return }
        frame = next
    }
}

// MARK: The kernel's side

#if hasFeature(Embedded)
/// A line that is made without the foundation's, whose bytes only the foundation can read.
/// It goes to the console alone, without the lock.
struct ConsoleLine {
    private var bytes = InlineArray<128, UInt8>(repeating: 0)
    private var count = 0

    mutating func add(_ byte: UInt8) {
        if count == 128 { write() }
        bytes[count] = byte
        count += 1
    }

    mutating func add(_ text: StaticString) {
        // Sound: a StaticString's pointer is to that many bytes.
        for index in 0..<text.utf8CodeUnitCount { add(unsafe text.utf8Start[index]) }
    }

    mutating func add(decimal number: UInt64) {
        var place: UInt64 = 1
        while number / place >= 10 { place *= 10 }
        while place > 0 {
            add(UInt8(truncatingIfNeeded: 0x30 + number / place % 10))
            place /= 10
        }
    }

    /// With "0x", and no leading zeros.
    mutating func add(hex number: UInt64) {
        add(0x30)
        add(0x78)
        var shift: UInt64 = 60
        while shift > 0 && number >> shift == 0 { shift -= 4 }
        while true {
            let digit = UInt8(truncatingIfNeeded: number >> shift & 15)
            add(digit < 10 ? 0x30 + digit : 0x57 + digit)
            if shift == 0 { return }
            shift -= 4
        }
    }

    /// Writes what is there, and begins again.
    mutating func write() {
        if count == 0 { return }
        withUnsafeMutableBytes(of: &bytes) { raw in
            // Sound: the first `count` bytes of the line.
            unsafe console_write(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count)
        }
        count = 0
    }
}

private func say(_ text: StaticString) {
    var line = ConsoleLine()
    line.add(text)
    line.write()
}

private let wanted = Atomic<Bool>(false)
/// The CPU that runs the debugger, by our number plus one.
private let owner = Atomic<UInt32>(0)

/// `debug.kane.debugger=1`: a panic ends in the debugger.
public func enableDebuggerAfterPanic() { wanted.store(true, ordering: .relaxed) }

var isDebuggerWanted: Bool { wanted.load(ordering: .relaxed) }

/// Enters the debugger, from which `c` goes on. Only once the platform has started, which
/// gives it a console to read from.
@inline(never) public func debugBreak() {
    guard platform.isStarted else { return }
    let interrupts = interrupts_mask()
    var frame = frameHere(processor_frame())
    withUnsafeMutablePointer(to: &frame) { frame in
        let me = cpuHint()
        // Sound: the frame stays while the debugger runs.
        unsafe setStoppedFrame(of: me, to: UInt(bitPattern: frame))
        runDebugger(afterPanic: false)
    }
    interrupts_restore(interrupts)
}

/// Interrupts are masked, and this CPU's frame is noted. Returns when `c` was typed, which
/// is refused after a panic.
func runDebugger(afterPanic: Bool) {
    let me = cpuHint()
    let (isFirst, first) = owner.compareExchange(expected: 0, desired: me + 1, ordering: .acquiringAndReleasing)
    // Another CPU debugs: this one is one of those that it stops.
    if !isFirst && first != me + 1 && !afterPanic { return }
    if !afterPanic { _ = stopOthers() }
    var line = ConsoleLine()
    line.add("debugger on CPU ")
    line.add(decimal: UInt64(me))
    line.add(". help lists the commands\n")
    line.write()
    while true {
        var typed = InlineArray<80, UInt8>(repeating: 0)
        let length = readLine(&typed)
        let command = DebugCommand.parse(typed.span.extracting(first: length))
        if command == .goOn {
            if !afterPanic { break }
            say("refused: the kernel has panicked\n")
            continue
        }
        run(command, me)
    }
    owner.store(0, ordering: .releasing)
    goOn()
}

/// Waits for a line, and echoes it. Halts where there is nothing to read from.
private func readLine(_ typed: inout InlineArray<80, UInt8>) -> Int {
    guard platform.isStarted, let console = platform.value.console else {
        say("no console to read from, halting\n")
        halt()
    }
    say("db> ")
    var count = 0
    while true {
        guard let byte = console.readByte() else {
            processor_pause()
            continue
        }
        var echo = ConsoleLine()
        switch byte {
        case 0x0d, 0x0a:
            // A line feed that follows a return gives an empty line, which says nothing.
            if count == 0 && byte == 0x0a { continue }
            say("\n")
            return count
        case 0x08, 0x7f:
            guard count > 0 else { continue }
            count -= 1
            echo.add("\u{8} \u{8}")
        case 0x20...0x7e:
            guard count < 80 else { continue }
            typed[count] = byte
            count += 1
            echo.add(byte)
        default: continue
        }
        echo.write()
    }
}

private func halt() -> Never {
    while true { processor_wait() }
}

/// The frame of a CPU that stands, or of this one.
private func frame(of cpu: UInt32) -> UnsafePointer<TrapFrame>? {
    guard cpu < UInt32(machineCpuCount), cpu == cpuHint() || stoppedCpus.contains(cpu) else {
        say("that CPU has not stopped\n")
        return nil
    }
    // Sound: the frame stays while its CPU stands.
    return unsafe UnsafePointer<TrapFrame>(bitPattern: stoppedFrame(of: cpu))
}

private func showCpus() {
    let done = stoppedCpus
    for cpu in 0..<UInt32(machineCpuCount) {
        var line = ConsoleLine()
        line.add("CPU ")
        line.add(decimal: UInt64(cpu))
        if cpu == cpuHint() {
            line.add(": the debugger's\n")
        } else if done.contains(cpu) {
            line.add(": stopped")
            // Sound: the frame stays while its CPU stands.
            if let found = unsafe UnsafePointer<TrapFrame>(bitPattern: stoppedFrame(of: cpu)) {
                line.add(" at ")
                // Sound: the same.
                line.add(hex: unsafe found.pointee.programCounter)
            }
            line.add("\n")
        } else {
            line.add(isRunning(cpu) ? ": did not stop\n" : ": takes no interrupts\n")
        }
        line.write()
    }
}

private func address(_ value: UInt64) {
    var line = ConsoleLine()
    line.add("    ")
    line.add(hex: value)
    line.add("\n")
    line.write()
}

private func showBacktrace(_ cpu: UInt32) {
    // Sound: `frame` gives the frame of a CPU that stands.
    guard let found = unsafe frame(of: cpu) else { return }
    say("  backtrace:\n")
    // Sound: the same.
    let (pc, pointer) = unsafe (found.pointee.programCounter, found.pointee.framePointer)
    if pc != 0 { address(pc) }
    #if arch(riscv64)
    let below = true
    #else
    let below = false
    #endif
    walkFrames(from: pointer, recordIsBelow: below, read: { readKernelWord($0) }) { address($0) }
}

private func showRegisters(_ cpu: UInt32) {
    // Sound: `frame` gives the frame of a CPU that stands.
    guard let found = unsafe frame(of: cpu) else { return }
    #if arch(x86_64)
    let names: InlineArray<24, StaticString> = [
        "rdi", "rsi", "rdx", "rcx", "r8", "r9", "rax", "rbx", "rbp", "r10", "r11", "r12", "r13", "r14", "r15",
        "trapno/fs/gs", "addr", "flags/es/ds", "err", "rip", "cs", "rflags", "rsp", "ss",
    ]
    #elseif arch(arm64)
    let names: InlineArray<36, StaticString> = [
        "sp", "lr", "elr", "spsr", "esr", "far", "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10",
        "x11", "x12", "x13", "x14", "x15", "x16", "x17", "x18", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26",
        "x27", "x28", "x29",
    ]
    #elseif arch(riscv64)
    let names: InlineArray<35, StaticString> = [
        "ra", "sp", "gp", "tp", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "s0", "s1", "s2", "s3", "s4", "s5", "s6",
        "s7", "s8", "s9", "s10", "s11", "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "sepc", "sstatus", "stval",
        "scause",
    ]
    #endif
    for index in 0..<names.count {
        var line = ConsoleLine()
        line.add("  ")
        line.add(names[index])
        line.add(" ")
        // Sound: a trap frame has that many words.
        line.add(hex: unsafe UnsafeRawPointer(found).load(fromByteOffset: 8 * index, as: UInt64.self))
        line.add("\n")
        line.write()
    }
}

private func examine(_ start: UInt64, _ count: Int) {
    for index in 0..<count {
        let at = start &+ UInt64(index) * 8
        var line = ConsoleLine()
        line.add(hex: at)
        if let value = readKernelWord(at) {
            line.add(": ")
            line.add(hex: value)
            line.add("\n")
            line.write()
        } else {
            line.add(": not mapped as RAM\n")
            return line.write()
        }
    }
}

private func showFrames() {
    var total: UInt64 = 0
    var free: UInt64 = 0
    var cached: UInt64 = 0
    forEachFrame { _, state in
        switch state {
        case .absent, .reserved: return
        case .free: free += 1
        case .kernel(.cached): cached += 1
        default: break
        }
        total += 1
    }
    var line = ConsoleLine()
    line.add("frames, read without locks and so perhaps inexact: ")
    line.add(decimal: total)
    line.add(" in all, ")
    line.add(decimal: free)
    line.add(" free, ")
    line.add(decimal: cached)
    line.add(" in CPUs' caches\n")
    line.write()
}

private func showZones() {
    say("zones, read without locks and so perhaps inexact: name, size, used, cached, slabs\n")
    forEachZoneWithoutLocks { name, size, counts in
        var line = ConsoleLine()
        line.add("  ")
        line.add(name)
        line.add(" ")
        line.add(decimal: UInt64(size))
        line.add(" ")
        line.add(decimal: counts.used)
        line.add(" ")
        line.add(decimal: counts.cached)
        line.add(" ")
        line.add(decimal: counts.slabs)
        line.add("\n")
        line.write()
    }
}

private func showThreads() {
    var count: UInt64 = 0
    forEachDumpThread { thread in
        count += 1
        var line = ConsoleLine()
        line.add("  ")
        line.add(decimal: UInt64(thread.id))
        line.add(" ")
        for index in 0..<20 where thread.name[index] >= 0x20 && thread.name[index] < 0x7f { line.add(thread.name[index]) }
        line.add(" state ")
        line.add(decimal: UInt64(thread.state))
        if thread.cpu != .max {
            line.add(" on CPU ")
            line.add(decimal: UInt64(thread.cpu))
        }
        line.add(" sp ")
        line.add(hex: thread.savedStackPointer)
        line.add("\n")
        line.write()
    }
    if count == 0 { say("no threads yet\n") }
}

private func showMessages() {
    let ring = Console.messagePlace
    var at = ring.written - min(ring.written, ring.capacity)
    var line = ConsoleLine()
    while at < ring.written {
        line.add(messageByte(at, ring))
        at += 1
    }
    line.write()
}

private func run(_ command: DebugCommand, _ me: UInt32) {
    switch command {
    case .empty, .goOn: break
    case .help:
        say("help  cpus  bt [cpu]  regs [cpu]  x <address> [count]  threads  zones  frames  dmesg\n")
        say("c: go on   halt\n")
    case .cpus: showCpus()
    case .backtrace(let cpu): showBacktrace(cpu ?? me)
    case .registers(let cpu): showRegisters(cpu ?? me)
    case .examine(let address, let count): examine(address, count)
    case .threads: showThreads()
    case .zones: showZones()
    case .frames: showFrames()
    case .dmesg: showMessages()
    case .halt:
        say("halted\n")
        halt()
    case .unknown: say("no such command\n")
    case .badArgument: say("bad argument\n")
    }
}
#endif
