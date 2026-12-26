// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import DevFs
import Elf
import KernelFoundation
import KernelLinked
import Maps
import Processes
import Security
import SignalFrame
import Signals
import Synchronization
import SystemCalls
import Vfs

// The call tests (docs/lld/syscall-path.md, Tests; tests/calls/README): the program that
// stock ran, from real user mode, with the descriptors that it had there, and what it writes
// compared with what it wrote there. Its calls are those of the contract `.freebsd`.

/// The threads with numbers from here on, up to `firstStressed`, are of these tests.
var firstCaller: Int32 { 3000 }

private var stackStart: UInt64 { 0x1000_0000 }
private var stackPages: UInt64 { 16 }
private var scratch: UInt64 { 0x2000_0000 }
/// For ExecveTest.swift, which sets descriptors up in the same way.
var callScratch: UInt64 { scratch }

private enum Mode: UInt64, BitwiseCopyable { case calls, waits, beside, stress }

/// Where the program's `sigcode` is, which `execve` would give it.
private var sigcodeAt: UInt64 { 0x3000_0000 }

/// What the run that goes on has done. There is one at a time.
private struct Run: ~Copyable {
    let mode = Atomic<UInt64>(0)
    let entry = Atomic<UInt64>(0)
    let root = Atomic<UInt64>(0)
    let space = Atomic<UInt64>(0)
    let released = Atomic<UInt64>(0)
    let delivered = Atomic<UInt64>(0)
    let reads = Atomic<UInt64>(0)
    let readsReturned = Atomic<UInt64>(0)
    let wrong = Atomic<UInt64>(0)
    /// While a run's processes are there: its program's threads, and those it makes, are
    /// this test's, whatever their numbers.
    let isRunning = Atomic<UInt64>(0)
}

private let theRun = Late<Run>()

/// Before any process is made: the table of what is not built, and the boot option that logs
/// every program's calls.
func startCalls(_ loader: borrowing LoaderMetadata) {
    do throws(Errno) {
        try startSystemCalls(logsEveryCall: loader.isSet("debug.kane.log_calls", to: "1"))
        try theRun.start(Run())
    } catch {
        panic("no memory for the system calls")
    }
}

private func fail(_ bit: UInt64) { theRun.value.wrong.bitwiseOr(1 << bit, ordering: .relaxed) }

// MARK: The format's functions, for these threads

func calledSystemCall(
    _ thread: borrowing ProgramThread, _ caller: inout Caller, _ context: inout Sleepable
) -> CallEnding {
    let (number, at) = withUserFrame { ($0.callNumber, $0.programCounter) }
    let isRead = number == 3
    if isRead { theRun.value.reads.wrappingAdd(1, ordering: .releasing) }
    let ending = systemCall(thread, &caller, &context)
    // One that begins again has not returned: the program is back at its instruction.
    if isRead && withUserFrame({ $0.programCounter }) == at {
        theRun.value.readsReturned.wrappingAdd(1, ordering: .releasing)
    }
    return ending
}

/// Whether the format's calls are for this test.
func isCallTest() -> Bool {
    theRun.isStarted && theRun.value.isRunning.load(ordering: .acquiring) != 0
}

/// The run that is compared with stock, and the stress run, have their signals delivered and
/// their faults turned into signals by the real functions.
private func isReal() -> Bool {
    let mode = theRun.value.mode.load(ordering: .relaxed)
    return mode == Mode.calls.rawValue || mode == Mode.stress.rawValue
}

func calledDelivery(_ thread: borrowing ProgramThread, _ taken: TakenSignal, _ context: inout Sleepable) {
    if isReal() {
        return deliverSignal(thread, taken, &context)
    }
    callerDelivered()
}

func calledTrap(
    _ thread: borrowing ProgramThread, _ trap: Trap, _ refusal: FaultRefusal?, _ context: inout Sleepable
) {
    if isReal() {
        return programTrapSignal(thread, trap, refusal, &context)
    }
    callerTrapped(trap, &context)
}

func callerReleased() { theRun.value.released.wrappingAdd(1, ordering: .releasing) }

func callerDelivered() { theRun.value.delivered.wrappingAdd(1, ordering: .releasing) }

func callerTrapped(_ trap: Trap, _ context: inout Sleepable) {
    if case .page(let fault) = trap { log("  calls: the program faults at \(hex: fault.address)") }
    fail(0)
    _ = programs.value.withCurrent { $0.endProcess(.exited(98), &context) }
}

// MARK: What it has to write

/// What the program writes in mode `mode`, and the line that says how it ended.
@_lifetime(immortal)
private func expected(_ mode: Mode) -> RawSpan {
    // The second result is the third argument's register on amd64, and 0 elsewhere.
    #if arch(x86_64)
    let waits: StaticString = """
        a read that begins again = 0x1 0x1
        a read that is interrupted: errno 0x4
        exit 3

        """
    let beside: StaticString = """
        cap_enter beside a read = 0x0 0x5eed
        a read beside another thread = 0x1 0x1
        cap_getmode = 0x0 0x5eed
        the mode is 0x1
        exit 3

        """
    #else
    let waits: StaticString = """
        a read that begins again = 0x1 0x0
        a read that is interrupted: errno 0x4
        exit 3

        """
    let beside: StaticString = """
        cap_enter beside a read = 0x0 0x0
        a read beside another thread = 0x1 0x0
        cap_getmode = 0x0 0x0
        the mode is 0x1
        exit 3

        """
    #endif
    return switch mode {
    case .calls: constant(calls_transcript_address(), Int(calls_transcript_size()))
    case .waits: literal(waits)
    case .beside: literal(beside)
    case .stress: literal("stress is well\nexit 3\n")
    }
}

/// Bytes that are part of the kernel.
@_lifetime(immortal)
func constant(_ address: UInt64, _ count: Int) -> RawSpan {
    // Sound: the callers pass what is linked into the kernel, which stays.
    let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(address))!, byteCount: count)
    return unsafe _overrideLifetime(span, borrowing: ())
}

@_lifetime(immortal)
func literal(_ text: StaticString) -> RawSpan {
    // Sound: only the address, of a literal.
    constant(UInt64(UInt(bitPattern: unsafe text.utf8Start)), text.utf8CodeUnitCount)
}

/// Whether fd 1's file, and the line of the status 3, are what is expected. Else the log
/// has the first line that differs. The program is gone, so the file is read by `process`,
/// its parent, whose memory the running thread takes for that long.
@inline(never) private func matches(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    let mode = Mode(rawValue: theRun.value.mode.load(ordering: .relaxed))!
    return matches(process, wanted: expected(mode), files: mode == .calls ? 4 : 1, &context)
}

/// The same, for an output in `files` files, `/out` and `/out.2` to `/out.4`.
@inline(never) func matches(
    _ process: borrowing Ref<Process>, wanted: RawSpan, files count: Int, _ context: inout Sleepable
) -> Bool {
    let ending = literal("exit 3\n")
    do throws(Failure) {
        let space = process.object.state.withLock(&context) { state, _ in state.space!.share() }
        let files = process.object.state.withLock(&context) { state, _ in
            FileCaller(state.credential.share(), state.limits!.share(), state.files!.share(), state.directories!.share())
        }
        try or { () throws(Errno) in
            _ = try space.object.map(
                MapRequest(.fixed(scratch >> 12), pages: 1, Protection.read.union(.write)), &context)
        }
        AddressSpace.enter(space)
        var at = 0, line = 0
        var isSame = true
        for page in 0..<count where isSame {
            let name: StaticString = page == 0 ? "/out" : page == 1 ? "/out.2" : page == 2 ? "/out.3" : "/out.4"
            try compare(name, with: wanted, &at, &line, &isSame, files, space, &context)
        }
        leaveProgramMemory()
        space.end(&context)
        files.end(&context)
        // What is left is the last line.
        if isSame && wanted.byteCount - at == ending.byteCount {
            var rest = true
            for index in 0..<ending.byteCount
            where wanted.load(fromByteOffset: at + index, as: UInt8.self)
                != ending.load(fromByteOffset: index, as: UInt8.self) {
                rest = false
            }
            if rest { return true }
        }
        report(wanted, line)
    } catch {
        log("  calls: what the program wrote cannot be read")
    }
    return false
}

/// Compares the file `name` with what comes next in `wanted`, through the scratch page of
/// `space`, which the running thread has for now.
@inline(never) private func compare(
    _ name: StaticString, with wanted: RawSpan, _ at: inout Int, _ line: inout Int, _ isSame: inout Bool,
    _ files: borrowing FileCaller, _ space: borrowing Use<AddressSpace>, _ context: inout Sleepable
) throws(Failure) {
    let file = try openFile(from: nil, literal(name), .read, .none, creationMode: 0, files, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        while isSame {
            let buffers = try or { () throws(Errno) in try Buffers(UserRange(UInt(scratch), count: 256)) }
            let count = try file.read(into: buffers, of: space.object, &context)
            if count == 0 { break }
            let chunk = try or { () throws(Errno) in
                try space.object.read(InlineArray<32, UInt64>.self, UserInput(truncatingIfNeeded: UInt(scratch)), &context)
            }
            for index in 0..<count {
                let got = UInt8(truncatingIfNeeded: chunk[index / 8] >> (8 * (index % 8)))
                if at >= wanted.byteCount || wanted.load(fromByteOffset: at, as: UInt8.self) != got {
                    isSame = false
                    break
                }
                at += 1
                if got == 10 { line = at }
            }
        }
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
}

@inline(never) private func report(_ wanted: RawSpan, _ start: Int) {
    var text = InlineArray<120, UInt8>(repeating: 0)
    var count = 0
    while start + count < wanted.byteCount && count < 120 {
        let byte = wanted.load(fromByteOffset: start + count, as: UInt8.self)
        if byte == 10 { break }
        text[count] = byte
        count += 1
    }
    let line = text.span.extracting(first: count)
    var number = 1
    for index in 0..<start where wanted.load(fromByteOffset: index, as: UInt8.self) == 10 { number += 1 }
    log("  calls: line \(number) differs, where stock wrote: \(line)")
}

// MARK: The descriptors

/// Opens `path` in the test's directory and enters it at `number`.
private func open(
    _ path: StaticString, _ mode: OpenMode, at number: Int32, _ files: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) {
    // The runs share the directory.
    let options: OpenOptions = mode.contains(.write) ? .create | .truncate : .create
    let file = try openFile(from: nil, literal(path), mode, options, creationMode: 0o644, files, &context)
    do throws(Errno) {
        _ = try files.files.object.enter(file, .none, limit: 1024, minimum: Int(number), &context)
    } catch {
        throw .errno(error)
    }
}

/// What tests/calls/README says, and record.sh does on stock.
@inline(never) func setUpDescriptors(
    _ process: borrowing Ref<Process>, _ space: borrowing Use<AddressSpace>, _ context: inout Sleepable
) throws(Failure) {
    let files = process.object.state.withLock(&context) { state, _ in
        FileCaller(state.credential.share(), state.limits!.share(), state.files!.share(), state.directories!.share())
    }
    try open("/nothing", .read, at: 0, files, &context)
    try open("/out", .write, at: 1, files, &context)
    try open("/console", .write, at: 2, files, &context)
    try open("/in", .write, at: 10, files, &context)
    try fill(10, space, files, &context)
    try open("/in", .read, at: 3, files, &context)
    try open("/w", .write, at: 4, files, &context)
    try open("/w", .read, at: 5, files, &context)
    try or { () throws(Errno) in
        let unread = try makePipe(.none, files, &context)
        let pipe = try makePipe(.none, files, &context)
        _ = try take(unread, pipe, files, &context)
    }
    _ = files.directories.object.setCreationMask(0o22, &context)
    files.end(&context)
}

/// Enters the two pipes: the write end of one whose read end closes at 7, the other at 8
/// and 9.
@inline(never) private func take(
    _ unread: consuming PipeFiles, _ pipe: consuming PipeFiles, _ files: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Errno) {
    let lost = unread.first.share()
    let write = unread.second.share()
    _ = consume unread
    lost.end(&context)
    _ = try files.files.object.enter(write, .none, limit: 1024, minimum: 7, &context)
    let first = pipe.first.share()
    let second = pipe.second.share()
    _ = consume pipe
    _ = try files.files.object.enter(first, .none, limit: 1024, minimum: 8, &context)
    _ = try files.files.object.enter(second, .none, limit: 1024, minimum: 9, &context)
}

/// The sixteen bytes of fd 3's file, written at `number`, which is closed again.
private func fill(
    _ number: Int32, _ space: borrowing Use<AddressSpace>, _ files: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    try or { () throws(Errno) in try space.object.write(literal("0123456789abcdef"), at: scratch, &context) }
    let file = try or { () throws(Errno) in
        try files.files.object.file(Descriptor(number), .CAP_WRITE, &context)
    }
    let buffers = try or { () throws(Errno) in try Buffers(UserRange(UInt(scratch), count: 16)) }
    do throws(WriteFailure) {
        _ = try file.write(from: buffers, of: space.object, files, &context)
    } catch {
        fail(1)
    }
    file.end(&context)
    try or { () throws(Errno) in try files.files.object.close(Descriptor(number), &context) }
}

// MARK: The program's memory

private struct Parsed: BitwiseCopyable {
    var entry: UInt64 = 0
    var segments = InlineArray<8, ElfSegment?>(repeating: nil)
}

@inline(never) private func parse(_ file: RawSpan) throws(ElfError) -> Parsed {
    #if arch(x86_64)
    let machine = ElfMachine.amd64
    #elseif arch(arm64)
    let machine = ElfMachine.arm64
    #else
    let machine = ElfMachine.riscv64
    #endif
    let page = file.extracting(first: 4096)
    let image = try ElfImage(
        try ElfHeader(page: page, for: machine), page: page, table: file.extracting(first: 0),
        fileSize: UInt64(file.byteCount), role: .program)
    var parsed = Parsed()
    parsed.entry = image.header.entry
    if image.header.programHeaderCount > 8 { throw .tooManyHeaders }
    for index in 0..<image.header.programHeaderCount {
        parsed.segments[index] = try image.segment(at: index, base: 0)
    }
    return parsed
}

/// The program and its stack as ExecveTest.swift takes them, which writes its own words.
func loadCallsProgram(_ space: borrowing Use<AddressSpace>, _ context: inout Sleepable) throws(Errno) -> UInt64 {
    try load(space, .calls, &context)
}

/// Maps the program and its stack, with `argv` of "calls" and the mode. Returns the entry.
@inline(never) private func load(
    _ space: borrowing Use<AddressSpace>, _ mode: Mode, _ context: inout Sleepable
) throws(Errno) -> UInt64 {
    let file = constant(calls_program_address(), Int(calls_program_size()))
    let parsed: Parsed
    do throws(ElfError) {
        parsed = try parse(file)
    } catch {
        throw error.errno
    }
    var end: UInt64 = 0
    for index in 0..<8 {
        if let segment = parsed.segments[index] {
            try load(segment, of: file, into: space, &context)
            end = max(end, segment.address + segment.memorySize)
        }
    }
    // For `break`, of amd64 alone: the data segment begins behind the program.
    space.object.setDataSegment(start: (end + 4095) >> 12, pages: 0, &context)
    try loadSigcode(space, &context)
    _ = try space.object.map(
        MapRequest(.fixed(stackStart >> 12), pages: stackPages, Protection.read.union(.write)), &context)
    _ = try space.object.map(MapRequest(.fixed(scratch >> 12), pages: 1, Protection.read.union(.write)), &context)
    let top = stackStart + stackPages * 4096 - 64
    var words = InlineArray<8, UInt64>(repeating: 0)
    words[0] = mode == .calls ? 1 : 2
    words[1] = top + 32
    words[2] = mode == .calls ? 0 : top + 40
    // "calls", and the mode, "waits", "beside" or "stress", as words.
    words[4] = 0x73_6c6c_6163
    words[5] = switch mode {
    case .waits: 0x73_7469_6177
    case .stress: 0x7373_6572_7473
    default: 0x6564_6973_6562
    }
    try space.object.write(words.span.bytes, at: top, &context)
    return parsed.entry
}

@inline(never) private func loadSigcode(_ space: borrowing Use<AddressSpace>, _ context: inout Sleepable) throws(Errno) {
    let page = PageSpan(first: sigcodeAt >> 12, count: 1)
    _ = try space.object.map(MapRequest(.fixed(page.first), pages: 1, Protection.read.union(.write)), &context)
    // Sound: only the addresses of the kernel's own bytes.
    let (start, end) = unsafe (
        UInt64(UInt(bitPattern: user_sigcode_bytes(0))), UInt64(UInt(bitPattern: user_sigcode_bytes(1))))
    try space.object.write(constant(start, Int(end - start)), at: sigcodeAt, &context)
    try space.object.protect(page, Protection.read.union(.execute), &context)
}

private func load(
    _ segment: ElfSegment, of file: RawSpan, into space: borrowing Use<AddressSpace>, _ context: inout Sleepable
) throws(Errno) {
    let first = segment.address >> 12
    let pages = (segment.address + segment.memorySize + 4095) / 4096 - first
    _ = try space.object.map(MapRequest(.fixed(first), pages: pages, Protection.read.union(.write)), &context)
    let bytes = file.extracting(Int(segment.fileOffset)..<Int(segment.fileOffset + segment.fileSize))
    try space.object.write(bytes, at: segment.address, &context)
    var protection = Protection.read
    if segment.protection.contains(.write) { protection = protection.union(.write) }
    if segment.protection.contains(.execute) { protection = protection.union(.execute) }
    try space.object.protect(PageSpan(first: first, count: pages), protection, &context)
}

// MARK: The threads

private enum Runner: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        let number = object.object.id % 10
        programs.value.give(object)
        _ = programs.value.withCurrent { $0.startRunning(&context) }
        do throws(Errno) {
            giveUserRegisters(try UserRegisters())
        } catch {
            panic("no memory for a test's registers")
        }
        // Sound: the process's space, which it has until its threads have ended.
        unsafe setOwnProgramRoot(theRun.value.root.load(ordering: .relaxed),
                                 space: theRun.value.space.load(ordering: .relaxed))
        begin(isFirst: number == 0, &context)
        let top = stackStart + stackPages * 4096 - 64
        withUserFrame {
            $0.start(at: theRun.value.entry.load(ordering: .relaxed), stack: top - UInt64(number) * 0x4000,
                     argument: top)
        }
        // Sound: the thread's own, and the line does not return.
        enterProgram(unsafe Sleepable())
    }

    /// The first thread makes the process what the program expects to start in.
    @inline(never) static func begin(isFirst: Bool, _ context: inout Sleepable) {
        if !isFirst { return }
        _ = programs.value.withCurrent { thread -> Void in
            let process = thread.process.share()
            let space = process.object.state.withLock(&context) { state, _ in state.space!.share() }
            do throws(Failure) {
                try setUpDescriptors(process, space, &context)
            } catch {
                fail(2)
            }
            space.end(&context)
        }
    }
}

/// A process of one run, whose parent is another.
private struct Started: ~Copyable {
    let parent: Ref<Process>
    let child: Ref<Process>
}

/// The child, loaded, with its limits and what it ignores.
@inline(never) private func prepare(
    _ mode: Mode, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) -> Started {
    let parent = try processes.process(nil, &context)
    let child = try processes.process(processReference(parent, &context), &context)
    guard let limits = Ref(Limits { kind in
        let most: UInt64 = switch kind {
        case .openFiles: 1024
        case .fileSize: 32768
        default: Limits.Limit.none
        }
        return Limits.Limit(current: most, maximum: most)
    }) else { throw .ENOMEM }
    var given: Ref<Limits>? = limits
    child.object.state.withLock(&context) { state, _ in
        state.limits = given.take()!
        state.image.signalCode = sigcodeAt
        do throws(Errno) {
            _ = try state.signals.actions.set(SignalAction(handler: 1), for: .pipe, isFirstProcess: false)
            _ = try state.signals.actions.set(SignalAction(handler: 1), for: .systemCall, isFirstProcess: false)
            _ = try state.signals.actions.set(SignalAction(handler: 1), for: .fileSize, isFirstProcess: false)
        } catch {
            panic("a test sets an action that there is not")
        }
    }
    let space = child.object.state.withLock(&context) { state, _ in state.space!.share() }
    theRun.value.mode.store(mode.rawValue, ordering: .relaxed)
    theRun.value.root.store(space.object.userRoot, ordering: .relaxed)
    theRun.value.space.store(UInt64(space.objectAddress), ordering: .relaxed)
    theRun.value.released.store(0, ordering: .relaxed)
    theRun.value.delivered.store(0, ordering: .relaxed)
    theRun.value.reads.store(0, ordering: .relaxed)
    theRun.value.readsReturned.store(0, ordering: .relaxed)
    theRun.value.wrong.store(0, ordering: .relaxed)
    do throws(Errno) {
        theRun.value.entry.store(try load(space, mode, &context), ordering: .relaxed)
    } catch {
        space.end(&context)
        throw error
    }
    space.end(&context)
    return Started(parent: parent, child: child)
}

private func startThread(
    _ number: Int32, _ process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> ThreadHandle {
    let thread = try newProgramThread(firstCaller + number, of: process, &context)
    return try spawn(Runner.self, thread, ThreadName("caller", Int(number)), priority: 120, on: .any, &context)
}

private func pause(_ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
}

/// Until `counter` is `least`, or until a second has passed for each of them, many times
/// over.
private func wait(_ counter: borrowing Atomic<UInt64>, _ least: UInt64, _ context: inout Sleepable) {
    var tries = 0
    while counter.load(ordering: .acquiring) < least {
        tries += 1
        if tries > 3000 { panic("a test's program does not go on") }
        pause(&context)
    }
}

/// Sends the reading thread `SIGUSR1`, which it has a handler for, and waits for it to be
/// taken.
private func interrupt(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    let before = theRun.value.delivered.load(ordering: .acquiring)
    let member = processReference(process, &context)
    sendSignal(.user1, to: member, thread: firstCaller, &context)
    wait(theRun.value.delivered, before + 1, &context)
}

/// The second thread of the runs that have one, and what goes with it.
@inline(never) private func drive(
    _ mode: Mode, _ process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) {
    wait(theRun.value.reads, 1, &context)
    // Long enough, nearly always, for the read to be asleep. It is right also when it is not.
    pause(&context)
    if mode == .beside {
        let second = try startThread(1, process, &context)
        second.join(&context)
        return
    }
    catchSignals(SignalSet(.user1), .restart, in: process, &context)
    for _ in 0..<3 {
        interrupt(process, &context)
        pause(&context)
        if theRun.value.readsReturned.load(ordering: .acquiring) != 0 {
            // It has not begun again. No data will come, so it is ended.
            fail(3)
            sendSignal(.kill, to: processReference(process, &context), &context)
            return
        }
    }
    let writer = try startThread(1, process, &context)
    writer.join(&context)
    wait(theRun.value.readsReturned, 1, &context)
    catchSignals(SignalSet(.user1), SignalFlags(rawValue: 0), in: process, &context)
    while theRun.value.readsReturned.load(ordering: .acquiring) < 2 {
        interrupt(process, &context)
        pause(&context)
    }
}

@inline(never) private func runProgram(
    _ mode: Mode, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Errno) -> Bool {
    let started = try prepare(mode, processes, &context)
    theRun.value.isRunning.store(1, ordering: .releasing)
    // What a post to the reader sends, to bring it out of its wait.
    let isDriven = mode == .waits || mode == .beside
    if isDriven { catchSignals(SignalSet(.user1), in: started.child, &context) }
    let first = try startThread(0, started.child, &context)
    if isDriven { try drive(mode, started.child, &context) }
    first.join(&context)
    let wrong = theRun.value.wrong.load(ordering: .relaxed)
    if wrong != 0 { log("  calls: wrong \(hex: wrong)") }
    let status = endProcess(started.child, &context)
    theRun.value.isRunning.store(0, ordering: .releasing)
    if status != .exited(3) { log("  calls: the program does not exit with 3") }
    let isRight = wrong == 0 && status == .exited(3) && matches(started.parent, &context)
    endProcess(started.parent, &context)
    return isRight
}

/// Makes `/dev` in the tests' root and mounts `devfs` there, as stock's has it.
@inline(never) func mountDeviceNodes(
    _ processes: borrowing TestProcesses, number: UInt64, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    let files = try newDescriptorTable()
    let caller = try rootCaller(processes.top, files)
    var mount: Ref<Mount>? = nil
    var failure: Errno? = nil
    do throws(Failure) {
        let directory = try createDirectory(from: nil, literal("/dev"), mode: 0o755, caller, &context)
        do throws(Errno) {
            mount = try mountDevfs(on: directory, number: number, &context)
        } catch {
            failure = error
        }
    } catch {
        if case .errno(let errno) = error { failure = errno }
    }
    caller.end(&context)
    guard let mount else { throw failure ?? .EINTR }
    return mount
}

func testCalls(_ context: inout Sleepable) {
    do throws(Errno) {
        let processes = try TestProcesses(mountNumber: 95, &context)
        let devices = try mountDeviceNodes(processes, number: 96, &context)
        let calls = try runProgram(.calls, processes, &context)
        log("  test calls as on stock: \(calls ? "passed" : "FAILED")")
        let waits = try runProgram(.waits, processes, &context)
        log("  test calls that a signal ends: \(waits ? "passed" : "FAILED")")
        let beside = try runProgram(.beside, processes, &context)
        log("  test calls beside a second thread: \(beside ? "passed" : "FAILED")")
        // Once to fill what stays, the transcript's file among it, and once more that has
        // to leave nothing.
        _ = try runProgram(.stress, processes, &context)
        let before = settled(&context)
        let stress = try runProgram(.stress, processes, &context)
        let isClean = isNothingLeft(before, &context)
        log("  test calls under stress: \(stress && isClean ? "passed" : "FAILED")")
        finishDropped(&context)
        try removeMount(devices, isForced: true, &context)
        processes.end(&context)
    } catch {
        log("  test calls: FAILED, errno \(error.rawValue)")
    }
}
