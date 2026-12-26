// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import KernelLinked
import Maps
import Processes
import Security
import SignalFrame
import Signals
import TmpFs
import Synchronization
import SystemCalls
import Vfs

// `execve` from real user mode (docs/lld/process-lifecycle.md, Execve), with FreeBSD's
// program format: the call tests' program and the probe of a new program's start, run as new
// processes and compared with stock; then threads of one process that run into each other,
// `vfork`, and each allocation failing in turn.

/// The threads with numbers from here on are of these tests.
private var firstExecve: Int32 { 6000 }
private var stackStart: UInt64 { 0x1000_0000 }
private var stackPages: UInt64 { 16 }
private var scratch: UInt64 { 0x2000_0000 }
private var top: UInt64 { stackStart + stackPages * 4096 - 64 }

/// What a thread of a process that is made by hand does before it runs the program.
private enum Action: UInt64, BitwiseCopyable {
    case run, vfork, failing, refused
}

private struct Shared: ~Copyable {
    let entry = Atomic<UInt64>(0)
    /// By thread: what it does, and with which allocation failing.
    let actions = Atomic<UInt64>(0)
    let failing = Atomic<UInt64>(0)
    /// The vfork child's status, or 1000 for none.
    let child = Atomic<UInt64>(1000)
    let wrong = Atomic<UInt64>(0)
}

private let shared = Late<Shared>()

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
private func wrong(_ bit: UInt64) { shared.value.wrong.bitwiseOr(1 << bit, ordering: .relaxed) }

private func pause(_ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 500, &context)
}

private func bytes(_ text: StaticString) throws(Errno) -> Table<UInt8> {
    var table = try Table<UInt8>(capacity: text.utf8CodeUnitCount)
    let from = literal(text)
    for index in 0..<from.byteCount { try table.append(from.load(fromByteOffset: index, as: UInt8.self)) }
    return table
}

private func ignored() -> SignalSet { SignalSet(.pipe) | SignalSet(.systemCall) | SignalSet(.fileSize) }

private func holdings(of process: borrowing Ref<Process>, _ context: inout Sleepable) -> FileCaller {
    process.object.state.withLock(&context) { state, _ in
        FileCaller(state.credential.share(), state.limits!.share(), state.files!.share(), state.directories!.share())
    }
}

private func space(of process: borrowing Ref<Process>, _ context: inout Sleepable) -> Use<AddressSpace> {
    process.object.state.withLock(&context) { state, _ in state.space!.share() }
}

// MARK: The programs' files

/// Writes a program that is linked into the kernel to `path`, through the memory of
/// `process`.
@inline(never) private func store(
    _ program: RawSpan, at path: StaticString, by process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Failure) {
    let memory = space(of: process, &context)
    let files = holdings(of: process, &context)
    try or { () throws(Errno) in
        _ = try memory.object.map(MapRequest(.fixed(scratch >> 12), pages: 1, Protection.read.union(.write)), &context)
    }
    let file = try openFile(from: nil, literal(path), .write, .create, creationMode: 0o755, files, &context)
    var done = 0
    while done < program.byteCount {
        let count = min(program.byteCount - done, 4096)
        try or { () throws(Errno) in
            try memory.object.write(program.extracting(done..<done + count), at: scratch, &context)
        }
        let buffers = try or { () throws(Errno) in try Buffers(UserRange(UInt(scratch), count: count)) }
        AddressSpace.enter(memory)
        do throws(WriteFailure) {
            _ = try file.write(from: buffers, of: memory.object, files, &context)
        } catch {
            wrong(1)
        }
        leaveProgramMemory()
        done += count
    }
    file.end(&context)
    files.end(&context)
    try or { () throws(Errno) in
        try memory.object.unmap(PageSpan(first: scratch >> 12, count: 1), &context)
    }
    memory.end(&context)
}

/// `/mnt`, where stock's recording has the probe: its path is part of what it compares.
@inline(never) private func makeMountPoint(
    by process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Failure) {
    let files = holdings(of: process, &context)
    try createDirectory(from: nil, literal("/mnt"), mode: 0o755, files, &context).end(&context)
    files.end(&context)
}

// MARK: A program that is started

/// Waits for `child` to be a zombie, and collects it.
@inline(never) private func waited(_ child: borrowing Ref<Process>, _ context: inout Sleepable) -> ExitStatus {
    var tries = 0
    while child.object.stage != .zombie {
        tries += 1
        if tries > 30000 { panic("a test's program does not end") }
        pause(&context)
    }
    return collectProcess(child, &context)
}

/// Starts `path` with the arguments `[path, first, second]` and the environment `A=1`, as a
/// child of `parent` with its holdings.
@inline(never) private func start(
    _ path: StaticString, _ first: StaticString, _ second: StaticString?, childOf parent: borrowing Ref<Process>,
    _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    var arguments = try ProgramArguments(limit: 4096)
    try arguments.addArgument(literal(path))
    try arguments.addArgument(literal(first))
    if let second { try arguments.addArgument(literal(second)) }
    try arguments.addEnvironment(literal("A=1"))
    let name = try bytes(path)
    let given = holdings(of: parent, &context)
    return try startProgram(.path(name), arguments, as: given, childOf: parent, ignoring: ignored(), &context)
}

/// A process with the descriptors of the call tests, and the limits.
@inline(never) private func newParent(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) -> Ref<Process> {
    let parent = try or { () throws(Errno) in try processes.process(nil, &context) }
    var made: Ref<Limits>? = Ref(Limits { kind in
        let most: UInt64 = switch kind {
        case .openFiles: 1024
        case .fileSize: 32768
        default: Limits.Limit.none
        }
        return Limits.Limit(current: most, maximum: most)
    })
    if made == nil { throw .errno(.ENOMEM) }
    let old = parent.object.state.withLock(&context) { state, _ in exchange(&state.limits, with: made.take()) }
    _ = consume old
    let memory = space(of: parent, &context)
    try or { () throws(Errno) in
        _ = try memory.object.map(
            MapRequest(.fixed(callScratch >> 12), pages: 1, Protection.read.union(.write)), &context)
    }
    AddressSpace.enter(memory)
    try setUpDescriptors(parent, memory, &context)
    leaveProgramMemory()
    try or { () throws(Errno) in
        try memory.object.unmap(PageSpan(first: callScratch >> 12, count: 1), &context)
    }
    memory.end(&context)
    return parent
}

/// Runs `path` and compares what it wrote to fd 1 with stock's.
@inline(never) private func compare(
    _ path: StaticString, _ argument: StaticString, _ wanted: RawSpan, files: Int = 1, _ processes: borrowing TestProcesses,
    _ context: inout Sleepable
) throws(Failure) -> Bool {
    let parent = try newParent(processes, &context)
    let child = try or { () throws(Errno) in
        try start(path, argument, nil, childOf: parent, &context)
    }
    let status = waited(child, &context)
    let isSame = matches(parent, wanted: wanted, files: files, &context)
    endProcess(parent, &context)
    if status != .exited(3) { log("  execve: \(path) ends otherwise") }
    return isSame && status == .exited(3)
}

@inline(never) private func chain(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) -> Bool {
    let parent = try newParent(processes, &context)
    let child = try or { () throws(Errno) in
        try start("/calls", "chain", "9", childOf: parent, &context)
    }
    let status = waited(child, &context)
    endProcess(parent, &context)
    return status == .exited(7)
}

// MARK: Processes that are made by hand

/// What thread `number` finds as its words: "calls" and `mode`.
private func words(_ number: Int32) -> UInt64 { stackStart + UInt64(number) * 256 }

private func write(
    _ mode: StaticString, for number: Int32, into memory: borrowing Use<AddressSpace>, _ context: inout Sleepable
) throws(Errno) {
    let at = words(number)
    var list = InlineArray<8, UInt64>(repeating: 0)
    list[0] = 2
    list[1] = at + 64
    list[2] = at + 72
    try memory.object.write(list.span.bytes, at: at, &context)
    var text = InlineArray<4, UInt64>(repeating: 0)
    text[0] = 0x73_6c6c_6163  // "calls"
    let from = literal(mode)
    for index in 0..<from.byteCount {
        text[1 + index / 8] |= UInt64(from.load(fromByteOffset: index, as: UInt8.self)) << (8 * (index % 8))
    }
    try memory.object.write(text.span.bytes, at: at + 64, &context)
}

private enum VforkChild: ForkedThread {
    /// On the parent's memory, with words of its own.
    static func run(_ context: inout Sleepable) {
        withUserFrame {
            $0.start(at: shared.value.entry.load(ordering: .relaxed), stack: top - 0x8000, argument: words(2))
        }
        enterProgram(consume context)
    }
}

private enum Runner: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        let number = object.object.id - firstExecve
        programs.value.give(object)
        _ = programs.value.withCurrent { thread -> Void in
            thread.startRunning(&context)
            do throws(Errno) {
                giveUserRegisters(try UserRegisters())
            } catch {
                panic("no memory for a test's registers")
            }
            thread.withCaller(&context) { caller, _ in AddressSpace.enter(caller.space) }
            let actions = shared.value.actions.load(ordering: .relaxed)
            let action = number == 0 ? Action(rawValue: actions)! : .run
            if action == .failing && replaceWithFailure(thread, &context) { return }
            if action == .vfork { vfork(thread, &context) }
            if action == .refused { refusals(thread, &context) }
            withUserFrame {
                $0.start(at: shared.value.entry.load(ordering: .relaxed), stack: top - UInt64(number) * 0x4000,
                         argument: words(number))
            }
        }
        enterProgram(consume context)
    }

    /// `execve` of "done" with one allocation failing. True: the thread has its new registers,
    /// or its process ends.
    @inline(never) static func replaceWithFailure(
        _ thread: borrowing ProgramThread, _ context: inout Sleepable
    ) -> Bool {
        thread.withCaller(&context) { caller, context -> Bool in
            if !thread.gatherAtBoundary(&context) { panic("a thread alone is gathered by another") }
            do throws(Errno) {
                var arguments = try ProgramArguments(limit: 4096)
                try arguments.addArgument(literal("/calls"))
                try arguments.addArgument(literal("done"))
                try arguments.addEnvironment(literal("A=1"))
                let name = try bytes("/calls")
                failAllocations(shared.value.failing.load(ordering: .relaxed))
                do throws(Failure) {
                    _ = try thread.replaceImage(.path(name), arguments, freebsdExecveBounds, &caller, &context)
                    failAllocations(0)
                    return true
                } catch {
                    failAllocations(0)
                    if error != .errno(.ENOMEM) { wrong(2) }
                }
            } catch {
                wrong(3)
            }
            thread.endGathering(&context)
            return false
        }
    }

    /// What `execve` refuses before its commit: the old program runs on.
    @inline(never) static func refusals(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
        // A script that names a script, one whose interpreter is not there, neither a script
        // nor ELF, empty, and open for writing.
        refused(thread, "/twice", .ENOEXEC, &context)
        refused(thread, "/lost", .ENOENT, &context)
        refused(thread, "/junk", .ENOEXEC, &context)
        refused(thread, "/empty", .ENOEXEC, &context)
        let files = holdings(of: thread.process, &context)
        do throws(Failure) {
            let file = try openFile(from: nil, literal("/script"), .write, .none, creationMode: 0, files, &context)
            refused(thread, "/script", .ETXTBSY, &context)
            file.end(&context)
        } catch {
            wrong(7)
        }
        files.end(&context)
    }

    @inline(never) static func refused(
        _ thread: borrowing ProgramThread, _ path: StaticString, _ expected: Errno, _ context: inout Sleepable
    ) {
        thread.withCaller(&context) { caller, context in
            if !thread.gatherAtBoundary(&context) { panic("a thread alone is gathered by another") }
            do throws(Errno) {
                var arguments = try ProgramArguments(limit: 4096)
                try arguments.addArgument(literal(path))
                let name = try bytes(path)
                do throws(Failure) {
                    _ = try thread.replaceImage(.path(name), arguments, freebsdExecveBounds, &caller, &context)
                    wrong(8)
                    return
                } catch {
                    if error != .errno(expected) { wrong(9) }
                }
            } catch {
                wrong(3)
            }
            thread.endGathering(&context)
        }
    }

    /// `vfork`, and then what `wait` says of the child, which by then has another program
    /// that reads from a pipe.
    @inline(never) static func vfork(_ thread: borrowing ProgramThread, _ context: inout Sleepable) {
        do throws(Failure) {
            let number = try forkProcess(thread, .vfork, running: VforkChild.self, &context)
            // It runs on with its new program: the parent writes what that reads.
            try release(thread, &context)
            var report = ChildReport()
            let one = WaitSelection(kind: WaitSelection.processKind, id: Int64(number))
            if try waitForChild(of: thread.process, one, .exited, &report, &context), report.status == 6 << 8 {
                shared.value.child.store(6, ordering: .relaxed)
            }
        } catch {
            wrong(4)
        }
    }

    /// Writes a byte into fd 9, the write end of fd 8.
    @inline(never) static func release(
        _ thread: borrowing ProgramThread, _ context: inout Sleepable
    ) throws(Failure) {
        try thread.withCaller(&context) { (caller, context) throws(Failure) in
            let file = try or { () throws(Errno) in
                try caller.file.files.object.file(Descriptor(9), .CAP_WRITE, &context)
            }
            let buffers = try or { () throws(Errno) in try Buffers(UserRange(UInt(words(0)), count: 1)) }
            do throws(WriteFailure) {
                _ = try file.write(from: buffers, of: caller.space.object, caller.file, &context)
            } catch {
                wrong(5)
            }
            file.end(&context)
        }
    }
}

/// A process with the call tests' program loaded, and the words of its threads.
@inline(never) private func load(
    _ parent: borrowing Ref<Process>, _ modes: InlineArray<3, StaticString>, _ processes: borrowing TestProcesses,
    _ context: inout Sleepable
) throws(Failure) -> Ref<Process> {
    let child = try or { () throws(Errno) in
        try processes.process(processReference(parent, &context), &context)
    }
    // The parent's descriptors, which `execve` takes a copy of for itself.
    let given = holdings(of: parent, &context)
    var table: Use<DescriptorTable>? = given.files.share()
    // `execve` closes it, in the copy of the shared table that it makes for the child.
    try or { () throws(Errno) in try given.files.object.setFlags(Descriptor(7), .closeOnExec, &context) }
    let old = child.object.state.withLock(&context) { state, _ in
        state.contract = .freebsd
        return exchange(&state.files, with: table.take())
    }
    old?.end(&context)
    given.end(&context)
    let memory = space(of: child, &context)
    try or { () throws(Errno) in
        shared.value.entry.store(try loadCallsProgram(memory, &context), ordering: .relaxed)
        for number in 0..<3 {
            try write(modes[number], for: Int32(number), into: memory, &context)
        }
    }
    memory.end(&context)
    return child
}

private func spawnRunner(
    _ number: Int32, _ thread: inout Ref<ProgramThread>?, _ context: inout Sleepable
) throws(Failure) -> ThreadHandle {
    guard let taken = thread.take() else { panic("a test's thread that was not made") }
    do throws(Errno) {
        return try spawn(Runner.self, taken, ThreadName("execve", Int(number)), priority: 120, on: .any, &context)
    } catch {
        throw .errno(error)
    }
}

/// One process, with one thread or two, to its end.
@inline(never) private func race(
    _ first: StaticString, _ second: StaticString?, _ action: Action, pauses: Bool,
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) -> ExitStatus {
    let parent = try newParent(processes, &context)
    let child = try load(parent, [first, second ?? "", "wait"], processes, &context)
    shared.value.actions.store(action.rawValue, ordering: .relaxed)
    // Both are in the process before either runs, as one that `thr_new` made is: a process
    // that has ended takes no thread.
    var first: Ref<ProgramThread>? = try or { () throws(Errno) in
        try newProgramThread(firstExecve, of: child, &context)
    }
    var other: Ref<ProgramThread>? = nil
    if second != nil {
        other = try or { () throws(Errno) in try newProgramThread(firstExecve + 1, of: child, &context) }
    }
    let one = try spawnRunner(0, &first, &context)
    if pauses { pause(&context) }
    if second != nil {
        let two = try spawnRunner(1, &other, &context)
        two.join(&context)
    }
    one.join(&context)
    let status = waited(child, &context)
    endProcess(parent, &context)
    return status
}

/// Threads of one process run into each other, `rounds` times.
@inline(never) private func races(
    _ rounds: UInt64, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) {
    var won: UInt64 = 0
    var left: UInt64 = 0
    var isRight = true
    for round in 0..<rounds {
        if try race("exec", "exec", .run, pauses: round % 2 == 0, processes, &context) != .exited(7) { isRight = false }
        let status = try race("exec", "quit", .run, pauses: round % 3 == 0, processes, &context)
        if status == .exited(7) { won += 1 } else if status == .exited(5) { left += 1 } else { isRight = false }
        if try race("quit", "exec", .run, pauses: round % 3 == 1, processes, &context) == .exited(5) { left += 1 }
        if try race("read", "exec", .run, pauses: round % 4 != 0, processes, &context) != .exited(7) { isRight = false }
    }
    log("    \(rounds) rounds of 4: execve won \(won) times against _exit, and _exit \(left)")
    report("two threads that exec at once, exec with a reader, exec against exit", isRight)
}

/// A script runs its interpreter with its own path as the last argument, and what a script
/// or a file may not be is refused.
@inline(never) private func scripts(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) {
    let writer = try or { () throws(Errno) in try processes.process(nil, &context) }
    try store(literal("#!/calls quit\n"), at: "/script", by: writer, &context)
    try store(literal("#!/script\n"), at: "/twice", by: writer, &context)
    try store(literal("#!/nowhere\n"), at: "/lost", by: writer, &context)
    try store(literal("neither\n"), at: "/junk", by: writer, &context)
    try store(literal(""), at: "/empty", by: writer, &context)
    endProcess(writer, &context)

    let parent = try newParent(processes, &context)
    let child = try or { () throws(Errno) in try start("/script", "x", nil, childOf: parent, &context) }
    report("a script runs its interpreter", waited(child, &context) == .exited(5))
    endProcess(parent, &context)
    report("what execve refuses leaves the program as it was",
           try race("quit", nil, .refused, pauses: false, processes, &context) == .exited(5))
}

@inline(never) private func vforked(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) -> Bool {
    shared.value.child.store(1000, ordering: .relaxed)
    // The parent quits when its child has its own program.
    let status = try race("quit", nil, .vfork, pauses: false, processes, &context)
    return status == .exited(5) && shared.value.child.load(ordering: .relaxed) == 6
}

/// Every allocation that `execve` makes fails in turn.
@inline(never) private func withoutMemory(
    _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) {
    shared.value.failing.store(0, ordering: .relaxed)
    if try race("quit", nil, .failing, pauses: false, processes, &context) != .exited(7) { wrong(6) }
    finishDropped(&context)
    let before = outstandingOfProcesses()
    var number: UInt64 = 0
    var refused = 0, killed = 0
    var isRight = true
    while number < 400 {
        number += 1
        shared.value.failing.store(number, ordering: .relaxed)
        let status = try race("quit", nil, .failing, pauses: false, processes, &context)
        if status == .exited(5) {
            refused += 1
        } else if status == .killed(.abort, hasCore: false) {
            killed += 1
        } else if status != .exited(7) {
            isRight = false
        }
        if !isNothingLeft(before, &context) { isRight = false }
        // Past the last one that `execve` makes, several in a row succeed.
        if status == .exited(7) && number > UInt64(refused + killed) + 8 { break }
    }
    log("    \(number) runs: \(refused) refused with the old program, \(killed) killed")
    report("each allocation of execve fails in turn and leaves nothing", isRight && refused > 0 && killed > 0)
}

// MARK: Stock's shell

private func shellStarted(
    _ top: borrowing Use<Vnode>, _ parent: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Failure) -> Ref<Process> {
    let caller = try or { () throws(Errno) in try rootCaller(top, try newDescriptorTable()) }
    do throws(Failure) {
        for number in 0..<3 {
            let file = try openFile(from: nil, literal("/dev/console"), .read | .write, .none, creationMode: 0, caller, &context)
            do throws(Errno) {
                _ = try caller.files.object.enter(file, .none, limit: 1024, minimum: number, &context)
            } catch {
                throw .errno(error)
            }
        }
    } catch {
        caller.end(&context)
        throw error
    }
    var arguments: ProgramArguments? = nil
    var name: Table<UInt8>? = nil
    try or { () throws(Errno) in
        var made = try ProgramArguments(limit: 4096)
        try made.addArgument(literal("sh"))
        try made.addArgument(literal("-c"))
        try made.addArgument(literal("echo stock sh runs on KaneBSD; exit 4"))
        try made.addEnvironment(literal("PATH=/rescue"))
        arguments = consume made
        name = try bytes("/rescue/sh")
    }
    var given: FileCaller? = consume caller
    return try or { () throws(Errno) in
        try startProgram(.path(name.take()!), arguments.take()!, as: given.take()!, childOf: parent, &context)
    }
}

/// Stock's static `/rescue/sh`, where the root archive has it (`KANE_ROOT_ARCHIVE`): it says
/// how far the program gets with the calls that are built. The test's archive has none.
@inline(never) private func shell(
    _ root: borrowing Ref<Mount>, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) {
    let top = try or { () throws(Errno) in try tmpFsRoot(root.object, &context) }
    let caller = try or { () throws(Errno) in try rootCaller(top, try newDescriptorTable()) }
    var isThere = false
    do throws(Failure) {
        let file = try openFile(from: nil, literal("/rescue/sh"), .read, .none, creationMode: 0, caller, &context)
        file.end(&context)
        isThere = true
    } catch {}
    caller.end(&context)
    if isThere {
        let parent = try or { () throws(Errno) in try processes.process(nil, &context) }
        let child = try shellStarted(top, parent, &context)
        switch waited(child, &context) {
        case .exited(let status): log("  execve: stock's sh exits with \(status)")
        case .killed(let signal, _): log("  execve: stock's sh is killed by signal \(signal.rawValue)")
        }
        endProcess(parent, &context)
    }
    top.end(&context)
}

// MARK: All of it

@inline(never) func testExecve(
    _ loader: borrowing LoaderMetadata, _ root: borrowing Ref<Mount>?, _ context: inout Sleepable
) {
    let rounds = loader.number(of: "debug.kane.execve_rounds") ?? 25
    do throws(Failure) {
        try or { () throws(Errno) in try shared.start(Shared()) }
        let processes = try or { () throws(Errno) in try TestProcesses(mountNumber: 96, &context) }
        // The call tests open devices.
        let devices = try or { () throws(Errno) in try mountDeviceNodes(processes, number: 97, &context) }
        do throws(Failure) {
            try run(rounds, processes, &context)
            switch root {
            case .some(let mount): try shell(mount, processes, &context)
            case .none: break
            }
        } catch {
            report("execve: the test cannot go on", false)
        }
        finishDropped(&context)
        try or { () throws(Errno) in try removeMount(devices, isForced: true, &context) }
        processes.end(&context)
    } catch {
        report("execve: no memory for the test", false)
    }
}

@inline(never) private func run(
    _ rounds: UInt64, _ processes: borrowing TestProcesses, _ context: inout Sleepable
) throws(Failure) {
    let writer = try or { () throws(Errno) in try processes.process(nil, &context) }
    try store(constant(calls_program_address(), Int(calls_program_size())), at: "/calls", by: writer, &context)
    try makeMountPoint(by: writer, &context)
    try store(constant(probe_program_address(), Int(probe_program_size())), at: "/mnt/probe", by: writer, &context)
    endProcess(writer, &context)

    let calls = constant(calls_transcript_address(), Int(calls_transcript_size()))
    let probe = constant(probe_transcript_address(), Int(probe_transcript_size()))
    // Relaxed, here and below: a switch.
    let random = programRandomisation.load(ordering: .relaxed)
    programRandomisation.store(0, ordering: .relaxed)
    report("the call tests' program, started by execve, writes what it writes on stock",
           try compare("/calls", "calls", calls, files: 4, processes, &context))
    report("a new program finds what stock's finds", try compare("/mnt/probe", "x", probe, processes, &context))
    programRandomisation.store(random, ordering: .relaxed)
    report("the same with its parts in random places", try compare("/mnt/probe", "x", probe, processes, &context))
    report("a program that runs itself again, nine times", try chain(processes, &context))
    try scripts(processes, &context)
    try races(1, processes, &context)
    finishDropped(&context)
    let before = outstandingOfProcesses()
    try races(rounds, processes, &context)
    report("exec from a vfork child, which wakes its parent", try vforked(processes, &context))
    report("the races leave nothing", isNothingLeft(before, &context))
    try withoutMemory(processes, &context)
    let bits = shared.value.wrong.load(ordering: .relaxed)
    if bits != 0 { log("  execve: wrong \(hex: bits)") }
    report("execve: nothing else went wrong", bits == 0)
}
