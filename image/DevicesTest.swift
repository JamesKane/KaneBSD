// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import DevFs
import KernelFoundation
import Processes
import Security
import Signals
import Synchronization
import Terminal
import TmpFs
import Vfs

// `devfs` and the console's terminal (docs/lld/vnode-layer.md), with real threads: the names,
// the devices, `/dev/fd` and `/dev/tty`, reading and writing, the way in from the serial port,
// and job control with processes that the test makes, as TreeTest.swift does. The line
// discipline's own tests are on the host (services/terminal).

private struct Failures: ~Copyable { let count = Atomic<Int>(0) }
private let failures = Failures()

private func expect(_ isRight: Bool, _ what: StaticString, _ detail: Int = 0) {
    if isRight { return }
    _ = failures.count.wrappingAdd(1, ordering: .relaxed)
    log("    wrong: \(what) \(detail)")
}

private func report(_ name: StaticString, _ before: Int) {
    log("  test \(name): \(failures.count.load(ordering: .relaxed) == before ? "passed" : "FAILED")")
}

private func failed() -> Int { failures.count.load(ordering: .relaxed) }

private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.now() &+ platform.value.frequency / 1000 * count }

private func code(_ errno: Errno) -> Int { Int(errno.rawValue) }

private func number(_ failure: Failure) -> Int {
    if case .errno(let errno) = failure { return code(errno) }
    return -1
}

// MARK: Who a thread of the test acts as

private struct Actor: BitwiseCopyable {
    var thread: UInt64 = 0
    var process: Int32 = 0
    var blocked = SignalSet.none
}

private let actors = Late<SpinLock<Table<Actor>>>()

private func act(as process: Int32, blocked: SignalSet = .none, _ context: inout Sleepable) {
    let me = KernelWorld().currentThread().rawValue
    actors.value.withLock(&context) { table, _ in
        for index in 0..<table.count where table[index].thread == me || table[index].thread == 0 {
            table[index] = process == 0 ? Actor() : Actor(thread: me, process: process, blocked: blocked)
            return
        }
    }
}

private func find(_ pid: Int32, _ context: inout Sleepable) -> Ref<Process>? {
    var found: Ref<Process>? = nil
    processTree.value.withLock(&context) { tree, _ in
        var next = tree.first?.share()
        while let process = next.take() {
            if process.object.id == pid { found = process.share() }
            next = process.object.links.withValue(&tree) { $0.nextInTree?.share() }
        }
    }
    return found
}

private func testCaller(_ context: inout Sleepable) -> TerminalCaller? {
    let me = KernelWorld().currentThread().rawValue
    let found = actors.value.withLock(&context) { table, _ -> Actor in
        for index in 0..<table.count where table[index].thread == me { return table[index] }
        return Actor()
    }
    if found.process == 0 { return programCaller(&context) }
    guard let process = find(found.process, &context) else { return nil }
    return TerminalCaller(process, blocked: found.blocked)
}

// MARK: Files

private struct Fixture: ~Copyable {
    let mount: Ref<Mount>
    let devices: Ref<Mount>
    var caller: FileCaller
}

@inline(never) private func newFixture(_ context: inout Sleepable) throws(Errno) -> Fixture {
    let mount = try mountTmpFs(Options(), on: nil, number: 92, &context)
    let top = try tmpFsRoot(mount.object, &context)
    let caller = try rootCaller(top, try newDescriptorTable())
    top.end(&context)
    let devices = try makeAndMount(caller, &context)
    return Fixture(mount: mount, devices: devices, caller: caller)
}

@inline(never) private func makeAndMount(
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    do throws(Failure) {
        let path: StaticString = "/dev"
        let directory = try createDirectory(from: nil, path.bytes, mode: 0o755, caller, &context)
        do throws(Errno) {
            return try mountDevfs(on: directory, number: 93, &context)
        } catch {
            throw .errno(error)
        }
    } catch {
        if case .errno(let errno) = error { throw errno }
        throw .ENOMEM
    }
}

@inline(never) private func end(_ fixture: consuming Fixture, _ context: inout Sleepable) {
    let mount = fixture.mount.share()
    let devices = fixture.devices.share()
    _ = consume fixture
    finishDropped(&context)
    do throws(Errno) {
        try removeMount(devices, isForced: true, &context)
        finishDropped(&context)
        try removeMount(mount, isForced: true, &context)
    } catch {
        expect(false, "no unmount", code(error))
    }
    finishDropped(&context)
}

/// The file, or nil and the error that was to be `refusal`.
@inline(never) private func open(
    _ path: StaticString, _ mode: OpenMode, _ caller: borrowing FileCaller, refusal: Errno? = nil,
    _ context: inout Sleepable
) -> Use<File>? {
    do throws(Failure) {
        let file = try openFile(from: nil, path.bytes, mode, .none, caller, &context)
        if refusal != nil { expect(false, path) }
        return file
    } catch {
        expect(number(error) == refusal.map(code), path, number(error))
        return nil
    }
}

/// One `read` or `write` of at most `count` bytes of `buffer`: how many moved, or minus the
/// error.
@inline(never) private func move(
    _ file: borrowing Use<File>, _ buffer: inout InlineArray<64, UInt8>, _ count: Int, isWrite: Bool,
    _ context: inout Sleepable
) -> Int {
    var span = buffer.mutableSpan
    var all = span.mutableBytes
    var part = all._mutatingExtracting(0..<count)
    var mover = DataMover(&part)
    var transfer = Transfer(offset: 0, mode: file.object.mode, sizeLimit: .max)
    transfer.request = count
    do throws(Failure) {
        if isWrite {
            try file.write(&mover, &transfer, &context)
        } else {
            try file.read(&mover, &transfer, &context)
        }
    } catch {
        return mover.moved > 0 ? mover.moved : -number(error)
    }
    return mover.moved
}

private func text(_ text: StaticString) -> InlineArray<64, UInt8> {
    var buffer = InlineArray<64, UInt8>(repeating: 0)
    for index in 0..<text.utf8CodeUnitCount { buffer[index] = text.bytes.load(fromByteOffset: index, as: UInt8.self) }
    return buffer
}

private func holds(_ buffer: InlineArray<64, UInt8>, _ count: Int, _ expected: StaticString) -> Bool {
    if count != expected.utf8CodeUnitCount { return false }
    for index in 0..<count where buffer[index] != expected.bytes.load(fromByteOffset: index, as: UInt8.self) {
        return false
    }
    return true
}

// MARK: The names and the devices

@inline(never) private func look(
    _ path: StaticString, _ kind: VnodeKind, _ mode: UInt16, links: UInt64, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) {
    do throws(Failure) {
        let vnode = try walk(from: nil, path.bytes, .noFollow, caller, &context)
        vnode.object.withShared(&context) { locked, context in
            do throws(Refusal) {
                let status = try locked.status(&context)
                expect(status.kind == kind && status.mode == mode && status.links == links, path, Int(status.mode))
                expect(status.owner == 0 && status.group == 0 && status.volume == 93, path, Int(status.owner))
            } catch {
                expect(false, path)
            }
        }
        vnode.end(&context)
    } catch {
        expect(false, path, number(error))
    }
}

/// How many names a directory has.
@inline(never) private func entries(
    _ path: StaticString, _ caller: borrowing FileCaller, _ context: inout Sleepable
) -> Int {
    do throws(Failure) {
        let directory = try walk(from: nil, path.bytes, .directory, caller, &context)
        var total = 0
        var cookie: UInt64 = 0
        var isAtEnd = false
        while !isAtEnd {
            var buffer = InlineArray<128, UInt8>(repeating: 0)
            var span = buffer.mutableSpan
            var used = 0
            directory.object.withShared(&context) { locked, context in
                var into = DirectoryEntries(span.mutableBytes, stockLimit: 4096)
                do throws(Refusal) {
                    isAtEnd = try locked.readDirectory(from: cookie, &into, &context)
                } catch {
                    isAtEnd = true
                }
                used = into.used
            }
            if used == 0 { break }
            DirectoryEntries.forEach(in: buffer.span.bytes.extracting(0..<used)) { _, _, _, next in
                total += 1
                cookie = next
            }
        }
        directory.end(&context)
        return total
    } catch {
        return -number(error)
    }
}

@inline(never) private func testNames(_ caller: borrowing FileCaller, _ context: inout Sleepable) {
    look("/dev", .directory, 0o555, links: 3, caller, &context)
    look("/dev/null", .characterDevice, 0o666, links: 1, caller, &context)
    look("/dev/zero", .characterDevice, 0o666, links: 1, caller, &context)
    look("/dev/full", .characterDevice, 0o666, links: 1, caller, &context)
    look("/dev/random", .characterDevice, 0o644, links: 1, caller, &context)
    look("/dev/urandom", .link, 0o755, links: 1, caller, &context)
    look("/dev/fd", .directory, 0o555, links: 2, caller, &context)
    look("/dev/fd/2", .characterDevice, 0o666, links: 1, caller, &context)
    look("/dev/stdin", .link, 0o755, links: 1, caller, &context)
    look("/dev/console", .characterDevice, 0o600, links: 1, caller, &context)
    look("/dev/ttyu0", .characterDevice, 0o600, links: 1, caller, &context)
    look("/dev/tty", .characterDevice, 0o666, links: 1, caller, &context)
    // `.`, `..` and each name.
    expect(entries("/dev", caller, &context) == 14, "the names of /dev", entries("/dev", caller, &context))
    expect(entries("/dev/fd", caller, &context) == 5, "the names of /dev/fd")
    _ = open("/dev/nothing", .read, caller, refusal: .ENOENT, &context)
    _ = open("/dev/null/x", .read, caller, refusal: .ENOTDIR, &context)
    // No kernel's thread has a controlling terminal.
    _ = open("/dev/tty", .read, caller, refusal: .ENXIO, &context)
    do throws(Failure) {
        let path: StaticString = "/dev/fd/1"
        switch try openPath(from: nil, path.bytes, .write, .none, caller, &context) {
        case .descriptor(let descriptor): expect(descriptor.rawValue == 1, "/dev/fd/1 names descriptor 1")
        case .file(let file):
            file.end(&context)
            expect(false, "/dev/fd/1 is a file")
        }
    } catch {
        expect(false, "/dev/fd/1", number(error))
    }
}

@inline(never) private func testSimple(_ caller: borrowing FileCaller, _ context: inout Sleepable) {
    var buffer = InlineArray<64, UInt8>(repeating: 7)
    if let null = open("/dev/null", .read | .write, caller, &context) {
        expect(move(null, &buffer, 64, isWrite: false, &context) == 0, "null reads nothing")
        expect(move(null, &buffer, 64, isWrite: true, &context) == 64, "null takes all")
        null.end(&context)
    }
    if let zero = open("/dev/zero", .read, caller, &context) {
        expect(move(zero, &buffer, 64, isWrite: false, &context) == 64 && buffer[0] == 0 && buffer[63] == 0, "zeros")
        expect(move(zero, &buffer, 1, isWrite: true, &context) == -code(.EBADF), "a file that is only read")
        zero.end(&context)
    }
    if let full = open("/dev/full", .write, caller, &context) {
        expect(move(full, &buffer, 8, isWrite: true, &context) == -code(.ENOSPC), "full")
        full.end(&context)
    }
    // There is no source of random numbers yet, and no weak one stands in.
    if let random = open("/dev/urandom", .read, caller, &context) {
        expect(move(random, &buffer, 8, isWrite: false, &context) == -code(.ENXIO), "random without a source")
        random.end(&context)
    }
}

// MARK: Reading and writing

private func settings(_ canonical: Bool, minimum: UInt8 = 1, time: UInt8 = 0) -> Termios {
    var termios = Termios(speed: 115200, control: ControlFlag.local)
    termios.local &= ~LocalFlag.echo
    if !canonical { termios.local &= ~LocalFlag.canonical }
    termios.characters[ControlCharacter.minimum] = minimum
    termios.characters[ControlCharacter.time] = time
    return termios
}

private func setUp(_ tty: borrowing Ref<Tty>, _ termios: Termios, _ context: inout Sleepable) {
    do throws(Failure) {
        try tty.object.setAttributes(termios, .drainedAndFlushed, &context)
    } catch {
        expect(false, "the settings", number(error))
    }
}

private func type(_ tty: borrowing Ref<Tty>, _ line: StaticString, _ context: inout Sleepable) {
    for index in 0..<line.utf8CodeUnitCount {
        _ = tty.object.receive(line.bytes.load(fromByteOffset: index, as: UInt8.self), &context)
    }
}

/// A thread that reads once, and what it got.
private struct Reader: Counted, ~Copyable {
    let references = RefCount()
    let file: Use<File>
    let process: Int32
    let result = Atomic<Int>(Int.min)
    let first = Atomic<Int>(0)
}

private enum ReadOnce: ThreadBody {
    static func run(_ object: consuming Ref<Reader>, _ context: inout Sleepable) {
        act(as: object.object.process, &context)
        var buffer = InlineArray<64, UInt8>(repeating: 0)
        let count = move(object.object.file, &buffer, 64, isWrite: false, &context)
        object.object.first.store(Int(buffer[0]), ordering: .relaxed)
        object.object.result.store(count, ordering: .releasing)
        act(as: 0, &context)
    }
}

private struct Reading: ~Copyable {
    let reader: Ref<Reader>
    var handle: ThreadHandle
}

@inline(never) private func startReading(
    _ file: borrowing Use<File>, as process: Int32, _ context: inout Sleepable
) throws(Errno) -> Reading {
    guard let reader = Ref(Reader(file: file.share(), process: process)) else { throw .ENOMEM }
    let handle = try spawn(ReadOnce.self, reader.share(), "reader", priority: 120, &context)
    return Reading(reader: reader, handle: handle)
}

private func isDone(_ reading: borrowing Reading) -> Bool {
    reading.reader.object.result.load(ordering: .acquiring) != Int.min
}

@inline(never) private func finish(_ reading: consuming Reading, _ context: inout Sleepable) -> (count: Int, first: Int) {
    let reader = reading.reader.share()
    reading.handle.join(&context)
    return (reader.object.result.load(ordering: .acquiring), reader.object.first.load(ordering: .relaxed))
}

@inline(never) private func testReading(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ context: inout Sleepable
) throws(Errno) {
    var buffer = InlineArray<64, UInt8>(repeating: 0)
    setUp(tty, settings(true), &context)
    type(tty, "one\rtwo\r", &context)
    expect(tty.object.inputAvailable(&context) == 4, "FIONREAD is the first line", tty.object.inputAvailable(&context))
    var count = move(file, &buffer, 64, isWrite: false, &context)
    expect(holds(buffer, count, "one\n"), "a line", count)
    count = move(file, &buffer, 2, isWrite: false, &context)
    expect(holds(buffer, count, "tw"), "a part of a line", count)
    count = move(file, &buffer, 64, isWrite: false, &context)
    expect(holds(buffer, count, "o\n"), "the rest of it", count)

    file.object.setMode(.doNotWait)
    expect(move(file, &buffer, 8, isWrite: false, &context) == -code(.EWOULDBLOCK), "a read that does not wait")
    file.object.setMode(.none)

    let reading = try startReading(file, as: 0, &context)
    sleepThread(until: milliseconds(20), &context)
    expect(!isDone(reading), "a read without input does not return")
    type(tty, "x\r", &context)
    let got = finish(reading, &context)
    expect(got.count == 2 && got.first == 0x78, "a sleeping reader is woken", got.count)

    setUp(tty, settings(false, minimum: 0, time: 1), &context)
    let start = platform.value.now()
    expect(move(file, &buffer, 8, isWrite: false, &context) == 0, "VTIME ends a read")
    expect(platform.value.now() &- start >= platform.value.frequency / 10, "VTIME is a tenth of a second")
}

@inline(never) private func testWriting(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ context: inout Sleepable
) {
    setUp(tty, settings(true), &context)
    var line = text("    written to /dev/console\n")
    expect(move(file, &line, 28, isWrite: true, &context) == 28, "a write")
    do throws(Failure) {
        try tty.object.drain(&context)
    } catch {
        expect(false, "a drain", number(error))
    }
    expect(tty.object.outputQueued(&context) == 0, "a drain leaves nothing")
}

private struct Writer: Counted, ~Copyable {
    let references = RefCount()
    let file: Use<File>
    let result = Atomic<Int>(Int.min)
}

private enum WriteOnce: ThreadBody {
    static func run(_ object: consuming Ref<Writer>, _ context: inout Sleepable) {
        var buffer = InlineArray<64, UInt8>(repeating: 0x2e)
        buffer[63] = 10
        let count = move(object.object.file, &buffer, 64, isWrite: true, &context)
        object.object.result.store(count, ordering: .releasing)
    }
}

/// `^S` stops the output, the queue fills, and what a `write` could not put there has not
/// been written. A flush wakes who sleeps for room.
@inline(never) private func testFullOutput(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ context: inout Sleepable
) throws(Errno) {
    var termios = settings(true)
    termios.output = 0
    setUp(tty, termios, &context)
    var buffer = InlineArray<64, UInt8>(repeating: 0x2e)
    do throws(Failure) {
        try tty.object.drain(&context)
        try tty.object.setStopped(true, &context)
    } catch {
        expect(false, "TIOCSTOP", number(error))
    }
    file.object.setMode(.doNotWait)
    var total = 0
    var count = 64
    var writes = 0
    while count > 0 && writes < 4096 {
        count = move(file, &buffer, 64, isWrite: true, &context)
        if count > 0 { total += count }
        writes += 1
    }
    file.object.setMode(.none)
    expect(total == tty.object.outputQueued(&context) && total > 1024, "a write counts what is queued", total)
    expect(count == -code(.EWOULDBLOCK) || writes < 4096, "a full queue", count)

    guard let writer = Ref(Writer(file: file.share())) else { throw .ENOMEM }
    let handle = try spawn(WriteOnce.self, writer.share(), "writer", priority: 120, &context)
    sleepThread(until: milliseconds(20), &context)
    expect(writer.object.result.load(ordering: .acquiring) == Int.min, "a write to a full queue sleeps")
    do throws(Failure) {
        try tty.object.flush(input: false, output: true, &context)
        try tty.object.setStopped(false, &context)
    } catch {
        expect(false, "TIOCFLUSH", number(error))
    }
    handle.join(&context)
    expect(writer.object.result.load(ordering: .acquiring) == 64, "a flush makes room")
    do throws(Failure) {
        try tty.object.drain(&context)
    } catch {
        expect(false, "a drain", number(error))
    }
}

/// A byte that the UART receives goes by the interrupt, the ring and the console's thread.
@inline(never) private func testPort(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ context: inout Sleepable
) throws(Errno) {
    guard let uart = platform.value.console else { return expect(false, "no UART") }
    setUp(tty, settings(false), &context)
    let reading = try startReading(file, as: 0, &context)
    // Another CPU may take the interrupt, and the byte, before the call has seen it.
    Console.whileHeld { _ = uart.loopbackToReceiver(0x4b) }
    let deadline = milliseconds(2000)
    while !isDone(reading) && platform.value.now() < deadline { sleepThread(until: milliseconds(1), &context) }
    if !isDone(reading) { type(tty, "?", &context) }
    let got = finish(reading, &context)
    expect(got.count == 1 && got.first == 0x4b, "a byte from the port reaches a reader", got.first)
}

// MARK: Job control

@inline(never) private func makeProcess(
    of parent: borrowing Ref<Process>, _ top: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    var id: Int32 = 0
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in id = try tree.reserveId() }
    guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: parent.object.serial))
    else { throw .ENOMEM }
    let made = try Process(id: id, childSignal: record, links: ProcessLinks(parent: nil, reaper: nil, group: nil)) {
        (serial) throws(Errno) in try newState(serial, top)
    }
    guard let child = Ref(made) else { throw .ENOMEM }
    let isMade = processTree.value.withLock(&context) { tree, spinning in
        let noted = tree.signalsNoted(by: ProcessRef(parent, &tree), &spinning)
        return tree.commitFork(child, of: ProcessRef(parent, &tree), noted: noted, &spinning)
    }
    if !isMade { throw .EAGAIN }
    return child
}

/// Its exit, and init's wait for it.
@inline(never) private func exitAndCollect(
    _ process: borrowing Ref<Process>, _ initial: borrowing Ref<Process>, _ context: inout Sleepable
) {
    processTree.value.withLock(&context) { tree, spinning in tree.beginExit(ProcessRef(process, &tree), &spinning) }
    empty(process, &context)
    processTree.value.withLock(&context) { tree, spinning in
        tree.leaveAsZombie(ProcessRef(process, &tree), status: .exited(0), usage: ResourceUsage(), &spinning)
    }
}

@inline(never) private func collectAll(_ initial: borrowing Ref<Process>, _ context: inout Sleepable) {
    do throws(Failure) {
        var report = ChildReport()
        let any = WaitSelection(kind: WaitSelection.allKind, id: 0)
        while try waitForChild(of: initial, any, .exited | .noHang, &report, &context) {}
    } catch {
        expect(number(error) == code(.ECHILD), "init's wait", number(error))
    }
}

private func catches(_ process: borrowing Ref<Process>, _ signal: Signal, _ context: inout Sleepable) {
    process.object.state.withLock(&context) { state, _ in
        do throws(Errno) {
            _ = try state.signals.actions.set(
                SignalAction(handler: 0x1000, flags: .restart), for: signal, isFirstProcess: false)
        } catch {}
    }
}

private func has(_ process: borrowing Ref<Process>, _ signal: Signal, _ context: inout Sleepable) -> Bool {
    process.object.state.withLock(&context) { state, _ in state.signals.pending.set.contains(signal) }
}

private func errorOf(_ body: () throws(Errno) -> Void) -> Int {
    do throws(Errno) {
        try body()
        return 0
    } catch {
        return code(error)
    }
}

/// A shell that leads a session on the terminal, and a job in a group of its own.
@inline(never) private func testJobs(
    _ tty: borrowing Ref<Tty>, _ caller: borrowing FileCaller, _ initial: borrowing Ref<Process>,
    _ context: inout Sleepable
) throws(Errno) {
    let directory = caller.directories.object.root(&context)
    let shell = try makeProcess(of: initial, directory, &context)
    let shellId = shell.object.id
    _ = try startSession(of: shell, &context)
    let job = try makeProcess(of: shell, directory, &context)
    let jobId = job.object.id
    try setProcessGroup(by: shell, of: jobId, to: 0, &context)
    let stopped = try makeProcess(of: shell, directory, &context)
    try setProcessGroup(by: shell, of: stopped.object.id, to: 0, &context)
    directory.end(&context)
    setUp(tty, settings(true), &context)

    act(as: jobId, &context)
    expect(errorOf { () throws(Errno) in try tty.object.setControlling(&context) } == code(.EPERM),
           "only a session's leader takes a terminal")
    expect(errorOf { () throws(Errno) in _ = try tty.object.foregroundGroup(&context) } == code(.ENOTTY),
           "a terminal that is not one's own")
    act(as: shellId, &context)
    expect(errorOf { () throws(Errno) in try tty.object.setControlling(&context) } == 0, "TIOCSCTTY")
    expect((try? tty.object.foregroundGroup(&context)) == shellId, "the leader's group is in front")
    expect((try? tty.object.sessionNumber(&context)) == shellId, "TIOCGSID")
    if let file = open("/dev/tty", .read | .write, caller, &context) {
        try testForeground(tty, file, shell, job, &context)
        try testStoppedJob(tty, file, shell, stopped, &context)
        testHangUp(file, shell, job, &context)
        file.end(&context)
    }
    act(as: 0, &context)
    exitAndCollect(job, initial, &context)
    exitAndCollect(stopped, initial, &context)
    exitAndCollect(shell, initial, &context)
    collectAll(initial, &context)
}

@inline(never) private func testForeground(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ shell: borrowing Ref<Process>,
    _ job: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) {
    var buffer = InlineArray<64, UInt8>(repeating: 0)
    let shellId = shell.object.id, jobId = job.object.id
    catches(job, .terminalInput, &context)
    catches(shell, .interrupt, &context)
    // The size stays over opens, as stock's does, and only a change sends the signal.
    do throws(Failure) {
        try tty.object.setWindowSize(WindowSize(), &context)
    } catch {
        expect(false, "TIOCSWINSZ to zero", number(error))
    }
    catches(shell, .windowSize, &context)
    type(tty, "\u{3}", &context)
    expect(has(shell, .interrupt, &context) && !has(job, .interrupt, &context), "^C goes to the foreground")
    do throws(Failure) {
        try tty.object.setWindowSize(WindowSize(rows: 25, columns: 80), &context)
    } catch {
        expect(false, "TIOCSWINSZ", number(error))
    }
    expect(has(shell, .windowSize, &context), "a new size sends SIGWINCH")
    expect(tty.object.windowSize(&context).columns == 80, "TIOCGWINSZ")

    // The job is behind, and a thread that blocks `SIGTTIN` cannot be stopped for it.
    act(as: jobId, blocked: SignalSet(.terminalInput), &context)
    expect(move(file, &buffer, 8, isWrite: false, &context) == -code(.EIO), "a background read that blocks SIGTTIN")

    let reading = try startReading(file, as: jobId, &context)
    let deadline = milliseconds(2000)
    while !has(job, .terminalInput, &context) && platform.value.now() < deadline {
        sleepThread(until: milliseconds(1), &context)
    }
    expect(has(job, .terminalInput, &context), "a background read sends SIGTTIN")
    sleepThread(until: milliseconds(10), &context)
    expect(!isDone(reading), "and does not return")
    act(as: shellId, &context)
    do throws(Failure) {
        try tty.object.setForegroundGroup(jobId, &context)
    } catch {
        expect(false, "TIOCSPGRP", number(error))
    }
    type(tty, "y\r", &context)
    let got = finish(reading, &context)
    expect(got.count == 2 && got.first == 0x79, "in front it reads", got.count)
    expect((try? tty.object.foregroundGroup(&context)) == jobId, "TIOCGPGRP")

    // The shell is behind now: with SIGTTOU ignored it may take the terminal back.
    act(as: shellId, blocked: SignalSet(.terminalOutput), &context)
    do throws(Failure) {
        try tty.object.setForegroundGroup(shellId, &context)
    } catch {
        expect(false, "TIOCSPGRP from behind", number(error))
    }
    act(as: shellId, &context)
}

/// What the next `ProgramRead` reads.
private let handed = Late<SpinLock<Ref<Reader>?>>()

/// A program's thread that reads once, with a program's attention.
private enum ProgramRead: ThreadBody {
    static func run(_ object: consuming Ref<ProgramThread>, _ context: inout Sleepable) {
        programs.value.give(object)
        read(&context)
        // Sound: this thread's own, which nobody uses again: the next line does not return.
        endCurrentThread(unsafe Sleepable())
    }

    @inline(never) private static func read(_ context: inout Sleepable) {
        guard let reader = handed.value.withLock(&context, { held, _ in held.take() }) else { panic("nothing to read") }
        _ = programs.value.withCurrent { thread -> Void in
            thread.startRunning(&context)
            var buffer = InlineArray<64, UInt8>(repeating: 0)
            let count = move(reader.object.file, &buffer, 64, isWrite: false, &context)
            reader.object.first.store(Int(buffer[0]), ordering: .relaxed)
            // The process stays: the test ends it.
            thread.takeOffList(&context)
            reader.object.result.store(count, ordering: .releasing)
        }
    }
}

/// A job behind that has done nothing about `SIGTTIN`: its read stops it, its parent is told,
/// and once it is in front and continued the same read goes on.
@inline(never) private func testStoppedJob(
    _ tty: borrowing Ref<Tty>, _ file: borrowing Use<File>, _ shell: borrowing Ref<Process>,
    _ job: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) {
    let shellId = shell.object.id, jobId = job.object.id
    guard let reader = Ref(Reader(file: file.share(), process: jobId)) else { throw .ENOMEM }
    handed.value.withLock(&context) { held, _ in held = reader.share() }
    let thread = try newProgramThread(900, of: job, &context)
    let reading = Reading(reader: reader, handle: try spawn(ProgramRead.self, thread, "job", priority: 120, &context))
    let deadline = milliseconds(2000)
    var isStopped = false
    while !isStopped && platform.value.now() < deadline {
        sleepThread(until: milliseconds(1), &context)
        isStopped = job.object.state.withLock(&context) { state, _ in
            state.stopped?.signal == .terminalInput && state.stopped?.isParentTold == true
        }
    }
    expect(isStopped, "a background read stops the job, and its parent is told")
    act(as: shellId, &context)
    do throws(Failure) {
        try tty.object.setForegroundGroup(jobId, &context)
        type(tty, "z\r", &context)
        sleepThread(until: milliseconds(10), &context)
        expect(!isDone(reading), "a stopped job does not read, though it is in front")
        let member = processReference(job, &context)
        sendSignal(.resume, to: member, &context)
        let got = finish(reading, &context)
        expect(got.count == 2 && got.first == 0x7a, "the job goes on with its read", got.count)
        act(as: shellId, blocked: SignalSet(.terminalOutput), &context)
        try tty.object.setForegroundGroup(shellId, &context)
    } catch {
        expect(false, "a job that is stopped", number(error))
    }
    act(as: shellId, &context)
}

/// The leader's exit, as Exit's step 8 calls it.
@inline(never) private func testHangUp(
    _ file: borrowing Use<File>, _ shell: borrowing Ref<Process>, _ job: borrowing Ref<Process>,
    _ context: inout Sleepable
) {
    var buffer = InlineArray<64, UInt8>(repeating: 0)
    catches(shell, .hangup, &context)
    terminalSessionEnds(job, &context)
    expect(!has(shell, .hangup, &context), "who leads no session hangs nothing up")
    terminalSessionEnds(shell, &context)
    expect(has(shell, .hangup, &context), "the foreground group is told of the hang-up")
    expect(move(file, &buffer, 8, isWrite: false, &context) == 0, "a dead terminal reads as at its end")
    expect(move(file, &buffer, 8, isWrite: true, &context) == -code(.ENXIO), "and takes nothing")
    expect(controllingTerminal(of: shell, &context) == 0, "the session has let it go")
}

// MARK: All of it

/// Process 1, which testTree has made.
private func firstProcess(_ context: inout Sleepable) throws(Errno) -> Ref<Process> {
    guard let found = find(1, &context) else { throw .ESRCH }
    return found
}

@inline(never) private func round(_ tty: borrowing Ref<Tty>, _ context: inout Sleepable) throws(Errno) {
    let fixture = try newFixture(&context)
    var before = failed()
    testNames(fixture.caller, &context)
    testSimple(fixture.caller, &context)
    report("devfs: names, devices and their errors", before)
    before = failed()
    if let file = open("/dev/console", .read | .write, fixture.caller, &context) {
        try testReading(tty, file, &context)
        testWriting(tty, file, &context)
        try testFullOutput(tty, file, &context)
        report("the terminal reads and writes", before)
        before = failed()
        try testPort(tty, file, &context)
        report("the serial port's input reaches the terminal", before)
        file.end(&context)
    }
    before = failed()
    let initial = try firstProcess(&context)
    try testJobs(tty, fixture.caller, initial, &context)
    report("job control on the terminal", before)
    end(fixture, &context)
}

private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

@inline(never) private func settle(_ context: inout Sleepable) {
    finishDropped(&context)
    while reapedThreads() < endedThreads() { sleepThread(until: milliseconds(1), &context) }
    finishDropped(&context)
}

@inline(never) func testDevices(_ console: borrowing Ref<Tty>?, _ context: inout Sleepable) {
    guard let tty = console?.share() else { return log("  test the console's terminal: FAILED") }
    do throws(Errno) {
        var table = try Table<Actor>(capacity: 4)
        for _ in 0..<4 { try table.append(Actor()) }
        try actors.start(SpinLock(table, rank: .object))
        try handed.start(SpinLock(nil, rank: .object))
        setTerminalCaller({ context in testCaller(&context) }, &context)
        // Twice to fill what stays.
        try round(tty, &context)
        try round(tty, &context)
        settle(&context)
        let before = outstanding()
        try round(tty, &context)
        var after = before
        for _ in 0..<200 {
            settle(&context)
            after = outstanding()
            if after.frames <= before.frames && after.items <= before.items { break }
            sleepThread(until: milliseconds(10), &context)
        }
        let isClean = after.frames <= before.frames && after.items <= before.items
        log("  test nothing is left of the devices' tests: \(isClean ? "passed" : "FAILED")")
        if !isClean { log("    frames \(before.frames) \(after.frames), items \(before.items) \(after.items)") }
        setTerminalCaller(nil, &context)
    } catch {
        log("    error \(error.rawValue)")
        log("  test the console's terminal: FAILED")
    }
}
