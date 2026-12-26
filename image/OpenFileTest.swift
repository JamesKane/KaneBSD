// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import Core
import KernelFoundation
import Security
import Synchronization
import Vfs

// Descriptors, open files, `read` and `write`, ranges and pipes (docs/lld/vnode-layer.md, Open
// files), over TreeFs and a program's address space. First what each call answers, one thread
// after another. Then threads on every CPU, with random preemption: what they write shows a
// torn write, a lost append or a byte that a pipe has lost.

private var memoryStart: UInt64 { 0x10_0000 }
/// Each thread has its own part of the program's memory.
private var memoryEach: UInt64 { 32 * 4096 }
private var workerCount: Int { 6 }
/// The bytes that one thread writes or reads at once, above what is held at once.
private var slotBytes: Int { 80 * 1024 }
private var slotCount: Int { 3 }
private var fileCount: Int { 3 }
private var descriptorLimit: Int { 16 }
private var sequenceBlocks: Int { 128 }

private struct Tally: ~Copyable {
    let failures = Atomic<Int>(0)
    let opens = Atomic<Int>(0)
    let writes = Atomic<Int>(0)
    let reads = Atomic<Int>(0)
    let truncations = Atomic<Int>(0)
    let broken = Atomic<Int>(0)
    let faults = Atomic<Int>(0)
}
private let tally = Tally()

private func count(_ counter: borrowing Atomic<Int>) { counter.wrappingAdd(1, ordering: .relaxed) }
private func value(_ counter: borrowing Atomic<Int>) -> Int { counter.load(ordering: .relaxed) }

// What calls the kernel, or logs, is not inlined into the tests: a test would have the locals
// of every call in its frame, and a kernel stack has 16 KiB.

@inline(never) private func expect(_ isRight: Bool, _ what: StaticString) {
    if isRight { return }
    count(tally.failures)
    log("    open files: \(what)")
}

private func number(_ failure: Failure) -> Int {
    switch failure {
    case .errno(let errno): Int(errno.rawValue)
    case .interrupted: -1
    case .overFileLimit: -2
    }
}

@inline(never) private func expectError(
    _ errno: Errno, _ what: StaticString, _ context: inout Sleepable,
    _ body: (inout Sleepable) throws(Failure) -> Void
) {
    do throws(Failure) {
        try body(&context)
        expect(false, what)
    } catch {
        if error != .errno(errno) {
            count(tally.failures)
            log("    open files: \(what): error \(number(error)), not \(errno.rawValue)")
        }
    }
}

private func expectRefused(_ errno: Errno, _ what: StaticString, _ body: () throws(Errno) -> Void) {
    do throws(Errno) {
        try body()
        expect(false, what)
    } catch {
        if error != errno {
            count(tally.failures)
            log("    open files: \(what): error \(error.rawValue), not \(errno.rawValue)")
        }
    }
}

/// For the tables' errors among those of files.
private func files<R: ~Copyable>(_ body: () throws(Errno) -> R) throws(Failure) -> R {
    do throws(Errno) { return try body() } catch { throw .errno(error) }
}

// MARK: A program's memory

private struct Memory: ~Copyable {
    let space: Use<AddressSpace>

    init(_ context: inout Sleepable) throws(Errno) {
        let space = try AddressSpace.make(MapLayout(first: 1, end: AddressSpace.endPage, text: 0x400, heapEnd: 0x600))
        let pages = UInt64(workerCount) * memoryEach / 4096
        _ = try space.object.map(MapRequest(.fixed(memoryStart >> 12), pages: pages, .read.union(.write)), &context)
        self.space = space
    }

    /// The running thread's program is this one, from here to `leave`.
    borrowing func enter() {
        // Sound: the space's use is held until every thread has left it.
        unsafe setOwnProgramRoot(space.object.userRoot, space: UInt64(space.objectAddress))
    }
    borrowing func leave() {
        // Sound: borrows nothing that could end before the mapping does.
        unsafe setOwnProgramRoot(0, space: 0)
    }
    consuming func end(_ context: inout Sleepable) {
        let space: Use<AddressSpace> = space
        space.end(&context)
    }
}

private func part(_ worker: Int) -> UInt { UInt(memoryStart + UInt64(worker) * memoryEach) }

private func range(_ start: UInt, _ count: Int) -> UserRange {
    do throws(Errno) { return try UserRange(start, count: count) } catch { panic("no range of a program") }
}

private func buffer(_ start: UInt, _ count: Int) throws(Errno) -> Buffers { try Buffers(range(start, count)) }

/// The same bytes as `count` pieces, one after another.
private func pieces(_ start: UInt, _ total: Int, _ number: Int) throws(Errno) -> Buffers {
    var list = try Buffers(capacity: number)
    var done = 0
    for index in 0..<number {
        let size = index == number - 1 ? total - done : total / number
        try list.append(range(start + UInt(done), size))
        done += size
    }
    return list
}

/// Sets `count` bytes of the program to `byte`.
@inline(never) private func fill(
    _ memory: borrowing Memory, _ start: UInt, _ total: Int, _ byte: UInt8, _ context: inout Sleepable
) throws(Errno) {
    let block = InlineArray<512, UInt8>(repeating: byte)
    var done = 0
    while done < total {
        let size = min(512, total - done)
        try memory.space.object.copyOut(block.span.bytes.extracting(0..<size), to: range(start + UInt(done), size), &context)
        done += size
    }
}

/// The byte that all `total` bytes are, or nil if they differ. With none it is 0.
@inline(never) private func uniform(
    _ memory: borrowing Memory, _ start: UInt, _ total: Int, _ context: inout Sleepable
) throws(Errno) -> UInt8? {
    var block = InlineArray<512, UInt8>(repeating: 0)
    var found: UInt8 = 0
    var done = 0
    while done < total {
        let size = min(512, total - done)
        var elements = block.mutableSpan
        var bytes = elements.mutableBytes
        try memory.space.object.copyIn(range(start + UInt(done), size), into: &bytes, &context)
        if done == 0 { found = block[0] }
        for index in 0..<size where block[index] != found { return nil }
        done += size
    }
    return found
}

// MARK: Calls

private func newCaller(
    _ top: borrowing Use<Vnode>, _ files: borrowing Use<DescriptorTable>, user: UInt32 = 0,
    fileSize: UInt64 = Limits.Limit.none
) throws(Errno) -> FileCaller {
    let credential = Credential(
        user: user, group: user, realUser: user, realGroup: user, savedUser: user, savedGroup: user,
        isInCapabilityMode: false)
    let most = UInt64(descriptorLimit)
    guard let held = Ref(credential),
          let limits = Ref(Limits { kind in
              kind == .fileSize ? Limits.Limit(current: fileSize, maximum: fileSize) : Limits.Limit(current: most, maximum: most)
          }),
          let directories = Ref(Directories(root: top.share(), current: top.share())) else { throw .ENOMEM }
    return FileCaller(held, limits, files.share(), Use(new: directories))
}

private func newTable() throws(Errno) -> Use<DescriptorTable> {
    guard let table = Ref(try DescriptorTable()) else { throw .ENOMEM }
    return Use(new: table)
}

@inline(never) private func open(
    _ caller: borrowing FileCaller, _ path: StaticString, _ mode: OpenMode, _ context: inout Sleepable
) throws(Failure) -> Use<File> {
    try open(caller, path, mode, .none, &context)
}

@inline(never) private func open(
    _ caller: borrowing FileCaller, _ path: StaticString, _ mode: OpenMode, _ options: OpenOptions,
    _ context: inout Sleepable
) throws(Failure) -> Use<File> {
    let none: Use<Vnode>? = nil
    return try openFile(from: none, path.bytes, mode, options, creationMode: 0o644, caller, &context)
}

@inline(never) private func write(
    _ file: borrowing Use<File>, _ memory: borrowing Memory, _ buffers: borrowing Buffers, at: Int64?,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Int {
    do throws(WriteFailure) {
        return try file.write(from: buffers, of: memory.space.object, at: at, caller, &context)
    } catch {
        switch error {
        case .failure(let failure): throw failure
        case .brokenPipe:
            count(tally.broken)
            throw .errno(.EPIPE)
        }
    }
}

@inline(never) private func read(
    _ file: borrowing Use<File>, _ memory: borrowing Memory, _ start: UInt, _ total: Int, at: Int64? = nil,
    _ context: inout Sleepable
) throws(Failure) -> Int {
    let buffers: Buffers
    do throws(Errno) { buffers = try buffer(start, total) } catch { throw .errno(error) }
    return try file.read(into: buffers, of: memory.space.object, at: at, &context)
}

@inline(never) private func writeBytes(
    _ file: borrowing Use<File>, _ memory: borrowing Memory, _ start: UInt, _ total: Int, at: Int64? = nil,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Int {
    let buffers: Buffers
    do throws(Errno) { buffers = try buffer(start, total) } catch { throw .errno(error) }
    return try write(file, memory, buffers, at: at, caller, &context)
}

@inline(never) private func moved(_ what: StaticString, _ wanted: Int, _ context: inout Sleepable,
                   _ body: (inout Sleepable) throws(Failure) -> Int) {
    do throws(Failure) {
        let got = try body(&context)
        if got != wanted {
            count(tally.failures)
            log("    open files: \(what): \(got) bytes, not \(wanted)")
        }
    } catch {
        count(tally.failures)
        log("    open files: \(what): error \(number(error))")
    }
}

// MARK: Descriptors

@inline(never) private func testDescriptors(
    _ top: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Errno) {
    let table = try newTable()
    let caller = try newCaller(top, table)
    do throws(Errno) {
        let file: Use<File>
        do throws(Failure) {
            file = try open(caller, "d", .read | .write, .create, &context)
        } catch {
            throw .EIO
        }
        expect(caller.mostDescriptors == descriptorLimit, "the limit of descriptors")
        try testDuplicates(table, file, &context)
        try testRights(table, &context)
        try testControlLimits(table, &context)
        try testForkAndExec(table, &context)
        try testClosing(table, file, &context)
        file.end(&context)
    } catch {
        expect(false, "descriptors")
    }
    table.end(&context)
}

@inline(never) private func testDuplicates(
    _ table: borrowing Use<DescriptorTable>, _ file: borrowing Use<File>, _ context: inout Sleepable
) throws(Errno) {
    let limit = descriptorLimit
    let first = try table.object.enter(file.share(), .none, limit: limit, &context)
    let second = try table.object.duplicate(first, limit: limit, &context)
    let high = try table.object.duplicate(first, minimum: 10, .closeOnExec, limit: limit, &context)
    expect(first.rawValue == 0 && second.rawValue == 1 && high.rawValue == 10, "the lowest free descriptor")
    expectRefused(.EINVAL, "F_DUPFD from the limit") { () throws(Errno) in
        _ = try table.object.duplicate(first, minimum: limit, limit: limit, &context)
    }
    expectRefused(.EBADF, "dup of nothing") { () throws(Errno) in
        _ = try table.object.duplicate(Descriptor(5), limit: limit, &context)
    }
    expectRefused(.EBADF, "dup2 beyond the limit") { () throws(Errno) in
        _ = try table.object.duplicate(first, onto: Descriptor(Int32(limit)), limit: limit, &context)
    }
    expectRefused(.EBADF, "dup2 of nothing onto itself") { () throws(Errno) in
        _ = try table.object.duplicate(Descriptor(5), onto: Descriptor(5), limit: limit, &context)
    }
    _ = try table.object.duplicate(first, onto: Descriptor(15), .closeOnFork, limit: limit, &context)
    _ = try table.object.duplicate(first, onto: second, limit: limit, &context)
    _ = try table.object.duplicate(first, onto: first, .closeOnExec, limit: limit, &context)
    expect(try table.object.flags(first, &context) == .closeOnExec, "dup2 onto itself adds the flags")
    try table.object.setFlags(first, .none, &context)
    expect(try table.object.flags(high, &context) == .closeOnExec, "close on exec")
    expect(try table.object.flags(Descriptor(15), &context) == .closeOnFork, "close on fork")
}

@inline(never) private func testRights(
    _ table: borrowing Use<DescriptorTable>, _ context: inout Sleepable
) throws(Errno) {
    let second = Descriptor(1)
    // Rights only get fewer, and take the lists of ioctls and fcntls with them.
    try table.object.limitRights(second, .CAP_READ, &context)
    expectRefused(.ENOTCAPABLE, "more rights") { () throws(Errno) in
        try table.object.limitRights(second, .all, &context)
    }
    expectRefused(.ENOTCAPABLE, "a right that is gone") { () throws(Errno) in
        try table.object.file(second, .CAP_WRITE, &context).end(&context)
    }
    try table.object.file(second, .CAP_READ, &context).end(&context)
    expectRefused(.ENOTCAPABLE, "fcntl without CAP_FCNTL") { () throws(Errno) in
        try table.object.file(second, command: .getStatus, &context).end(&context)
    }
    expect(try table.object.fcntls(second, &context) == .none, "fcntls without CAP_FCNTL")
}

@inline(never) private func testControlLimits(
    _ table: borrowing Use<DescriptorTable>, _ context: inout Sleepable
) throws(Errno) {
    let limit = descriptorLimit
    let first = Descriptor(0), high = Descriptor(10)
    var codes = InlineArray<2, UInt64>(repeating: 7)
    codes[1] = 9
    try table.object.limitIoctls(high, codes.span, &context)
    try table.object.file(high, control: ControlCode(9), &context).end(&context)
    expectRefused(.ENOTCAPABLE, "an ioctl that is not listed") { () throws(Errno) in
        try table.object.file(high, control: ControlCode(8), &context).end(&context)
    }
    let more = InlineArray<1, UInt64>(repeating: 8)
    expectRefused(.ENOTCAPABLE, "another ioctl") { () throws(Errno) in
        try table.object.limitIoctls(high, more.span, &context)
    }
    var listed = InlineArray<4, UInt64>(repeating: 0)
    var into = listed.mutableSpan
    expect(try table.object.ioctls(high, &into, &context) == 2, "two ioctls")
    expect(try table.object.ioctls(first, &into, &context) == nil, "all ioctls")
    try table.object.limitFcntls(high, .getStatus, &context)
    expectRefused(.ENOTCAPABLE, "more fcntls") { () throws(Errno) in
        try table.object.limitFcntls(high, .setStatus, &context)
    }
    expectRefused(.EINVAL, "an fcntl that is none") { () throws(Errno) in
        try table.object.limitFcntls(high, FcntlRights(rawValue: 1), &context)
    }
    // A copy of a descriptor has its rights and lists.
    let third = try table.object.duplicate(high, limit: limit, &context)
    expectRefused(.ENOTCAPABLE, "a limit is copied") { () throws(Errno) in
        try table.object.file(third, command: .setStatus, &context).end(&context)
    }
}

@inline(never) private func testForkAndExec(
    _ table: borrowing Use<DescriptorTable>, _ context: inout Sleepable
) throws(Errno) {
    let first = Descriptor(0), high = Descriptor(10)
    let child = try table.object.fork(&context)
    expectRefused(.EBADF, "closed on fork") { () throws(Errno) in _ = try child.object.flags(Descriptor(15), &context) }
    expect(try child.object.flags(high, &context) == .closeOnExec, "the child has the flags")
    child.object.execute(&context)
    expectRefused(.EBADF, "closed on exec") { () throws(Errno) in _ = try child.object.flags(high, &context) }
    try child.object.file(first, .CAP_WRITE, &context).end(&context)
    child.end(&context)
    try table.object.file(high, .CAP_READ, &context).end(&context)
}

@inline(never) private func testClosing(
    _ table: borrowing Use<DescriptorTable>, _ file: borrowing Use<File>, _ context: inout Sleepable
) throws(Errno) {
    let limit = descriptorLimit
    let first = Descriptor(0), second = Descriptor(1), high = Descriptor(10)
    try table.object.closeRange(0, 1, marking: .closeOnExec, &context)
    expect(try table.object.flags(second, &context) == .closeOnExec, "close_range marks")
    try table.object.close(first, &context)
    expectRefused(.EBADF, "a second close") { () throws(Errno) in try table.object.close(first, &context) }
    expectRefused(.EINVAL, "a range backwards") { () throws(Errno) in try table.object.closeRange(3, 2, &context) }
    try table.object.closeRange(1, 9, &context)
    expectRefused(.EBADF, "closed by the range") { () throws(Errno) in _ = try table.object.flags(second, &context) }
    // The table is full: the file was made all the same, and nothing is left of the open.
    var last = Descriptor(0)
    while true {
        do throws(Errno) {
            last = try table.object.enter(file.share(), .none, limit: limit, &context)
        } catch {
            expect(error == .EMFILE, "a full table")
            break
        }
    }
    expect(last.rawValue == Int32(limit - 1) || last.rawValue == 14, "the table is filled")
    table.object.closeFrom(-1, &context)
    expectRefused(.EBADF, "closefrom") { () throws(Errno) in _ = try table.object.flags(high, &context) }
    // It grows beyond its first places.
    let far = try table.object.enter(file.share(), .none, limit: 1000, minimum: 500, &context)
    expect(far.rawValue == 500, "a high descriptor")
    let farther = try table.object.fork(&context)
    try farther.object.file(far, .CAP_READ, &context).end(&context)
    farther.end(&context)
    // Nothing stays for the table's own end: the caller's use of the table is dropped and not
    // ended, so its files would be closed by the ender, some time later, and "d" be held open
    // to write while what follows asks who writes it.
    table.object.closeFrom(0, &context)
}

// MARK: Files

@inline(never) private func testOpen(_ top: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Errno) {
    let table = try newTable()
    let root = try newCaller(top, table), user = try newCaller(top, table, user: 1000)
    do throws(Failure) {
        try testRefusedOpens(root, user, &context)
        try testBusyText(root, &context)
    } catch {
        expect(false, "open")
    }
    table.end(&context)
}

@inline(never) private func testRefusedOpens(
    _ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    let none: Use<Vnode>? = nil
    let directory = try createDirectory(from: none, ("sub" as StaticString).bytes, mode: 0o755, root, &context)
    directory.end(&context)
    expectError(.EISDIR, "a directory to write", &context) { context throws(Failure) in
        try open(root, "sub", .write, &context).end(&context)
    }
    expectError(.EISDIR, "a directory to truncate", &context) { context throws(Failure) in
        try open(root, "sub", .read, .truncate, &context).end(&context)
    }
    expectError(.ENOENT, "nothing", &context) { context throws(Failure) in
        try open(root, "nothing", .read, &context).end(&context)
    }
    expectError(.ENOTDIR, "a file as a directory", &context) { context throws(Failure) in
        try open(root, "d", .read, .directory, &context).end(&context)
    }
    expectError(.EEXIST, "exclusive", &context) { context throws(Failure) in
        try open(root, "d", .read, .create | .exclusive, &context).end(&context)
    }
    // Stock's: with `O_DIRECTORY`, `O_CREAT` makes nothing, and `O_EXCL` is refused.
    expectError(.EINVAL, "make a directory by open", &context) { context throws(Failure) in
        try open(root, "new", .read, .create | .exclusive | .directory, &context).end(&context)
    }
    expectError(.ENOENT, "open a directory that is not there", &context) { context throws(Failure) in
        try open(root, "new", .read, .create | .directory, &context).end(&context)
    }
    expectError(.ENOTDIR, "a file as a directory, with O_CREAT", &context) { context throws(Failure) in
        try open(root, "d", .read, .create | .directory, &context).end(&context)
    }
    expectError(.EACCES, "another's file to write", &context) { context throws(Failure) in
        try open(user, "d", .write, &context).end(&context)
    }
    expectError(.EACCES, "another's file to truncate", &context) { context throws(Failure) in
        try open(user, "d", .read, .truncate, &context).end(&context)
    }
    try open(user, "d", .read, &context).end(&context)
}

@inline(never) private func testBusyText(
    _ root: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    let none: Use<Vnode>? = nil
    // Text is busy: a file that runs cannot be opened to write.
    let found = try walk(from: none, ("d" as StaticString).bytes, .none, root, &context)
    do throws(Errno) { try found.object.addRunner(&context) } catch { expect(false, "a runner") }
    expectError(.ETXTBSY, "a running file to write", &context) { context throws(Failure) in
        try open(root, "d", .write, &context).end(&context)
    }
    expectError(.ETXTBSY, "a running file to truncate", &context) { context throws(Failure) in
        try open(root, "d", .read, .truncate, &context).end(&context)
    }
    found.object.removeRunner(&context)
    let writer = try open(root, "d", .write, &context)
    expectRefused(.ETXTBSY, "to run what is written") { () throws(Errno) in try found.object.addRunner(&context) }
    writer.end(&context)
    do throws(Errno) {
        try found.object.addRunner(&context)
        found.object.removeRunner(&context)
    } catch {
        expect(false, "the count of writers stayed")
    }
    found.end(&context)

    let sub = try open(root, "sub", .read, .create | .directory, &context)
    if let use = sub.vnodeUse() {
        expect(use.object.kind == .directory, "the directory of a descriptor")
        use.end(&context)
    } else {
        expect(false, "the vnode of a descriptor")
    }
    sub.end(&context)
}

@inline(never) private func testBytes(
    _ top: borrowing Use<Vnode>, _ memory: borrowing Memory, _ context: inout Sleepable
) throws(Errno) {
    let table = try newTable()
    let root = try newCaller(top, table), limited = try newCaller(top, table, fileSize: 1000)
    let at = part(0)
    do throws(Failure) {
        let file = try open(root, "b", .read | .write, .create, &context)
        do throws(Errno) { try fill(memory, at, 4096, 7, &context) } catch { expect(false, "fill") }
        try testFirstBytes(file, root, memory, &context)
        try testPositions(file, root, memory, &context)
        try testHoles(file, root, memory, &context)
        try testBadBuffers(file, root, memory, &context)
        try testSizeLimit(file, root, memory, limited, &context)
        try testAppends(file, root, memory, &context)
        try testLong(file, root, memory, &context)
        file.end(&context)
    } catch {
        expect(false, "reading and writing")
    }
    table.end(&context)
}

@inline(never) private func testFirstBytes(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        moved("nothing at the start", 0, &context) { context throws(Failure) in try read(file, memory, back, 100, &context) }
        moved("a write", 100, &context) { context throws(Failure) in try writeBytes(file, memory, at, 100, root, &context) }
        moved("at the end", 0, &context) { context throws(Failure) in try read(file, memory, back, 100, &context) }
        expect(try file.seek(0, .current, &context) == 100, "the offset after a write")
        expect(try file.seek(-50, .end, &context) == 50, "from the end")
        moved("what is left", 50, &context) { context throws(Failure) in try read(file, memory, back, 100, &context) }
}

@inline(never) private func testPositions(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        moved("positioned", 10, &context) { context throws(Failure) in try read(file, memory, back, 10, at: 0, &context) }
        expect(try file.seek(0, .current, &context) == 100, "a positioned read moves nothing")
        expect(try file.seek(10, .data, &context) == 10, "data")
        expect(try file.seek(10, .hole, &context) == 100, "a hole")
        expectError(.ENXIO, "data beyond the end", &context) { context throws(Failure) in
            _ = try file.seek(100, .data, &context)
        }
        expectError(.EINVAL, "before the file", &context) { context throws(Failure) in
            _ = try file.seek(-1, .set, &context)
        }
        expectError(.EOVERFLOW, "beyond what an offset says", &context) { context throws(Failure) in
            _ = try file.seek(Int64.max, .end, &context)
        }
        expectError(.EINVAL, "a negative position", &context) { context throws(Failure) in
            _ = try read(file, memory, back, 1, at: -1, &context)
        }
        expectError(.EFBIG, "a write at the last offset", &context) { context throws(Failure) in
            _ = try writeBytes(file, memory, at, 10, at: Int64.max, root, &context)
        }
}

@inline(never) private func testHoles(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        // A hole reads as zeros, and truncation forgets what was there.
        moved("behind a hole", 10, &context) { context throws(Failure) in
            try writeBytes(file, memory, at, 10, at: 5000, root, &context)
        }
        moved("the hole", 100, &context) { context throws(Failure) in try read(file, memory, back, 100, at: 200, &context) }
        do throws(Errno) { expect(try uniform(memory, back, 100, &context) == 0, "a hole of zeros") } catch {}
        try file.setSize(50, root, &context)
        try file.setSize(100, root, &context)
        moved("after truncation", 50, &context) { context throws(Failure) in
            try read(file, memory, back, 50, at: 50, &context)
        }
        do throws(Errno) { expect(try uniform(memory, back, 50, &context) == 0, "what was cut off is gone") } catch {}
        expectError(.EINVAL, "a negative size", &context) { context throws(Failure) in
            try file.setSize(-1, root, &context)
        }
}

@inline(never) private func testBadBuffers(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory,
    _ context: inout Sleepable
) throws(Failure) {
        // The program's memory ends in the middle: what is there is moved, then `EFAULT`.
        let end = UInt(memoryStart + UInt64(workerCount) * memoryEach)
        expectError(.EFAULT, "a write from memory that ends", &context) { context throws(Failure) in
            _ = try writeBytes(file, memory, end - 100, 200, at: 0, root, &context)
        }
        expect(try file.status(&context).size == 100, "the size after the fault")
        expectError(.EFAULT, "a write from nothing", &context) { context throws(Failure) in
            _ = try writeBytes(file, memory, end, 200, at: 0, root, &context)
        }
        expectError(.EFAULT, "a read into memory that ends", &context) { context throws(Failure) in
            _ = try read(file, memory, end - 10, 200, at: 0, &context)
        }
        moved("a short file into a buffer that ends", 10, &context) { context throws(Failure) in
            try read(file, memory, end - 20, 200, at: 90, &context)
        }
        moved("the end of a file into nothing", 0, &context) { context throws(Failure) in
            try read(file, memory, end, 200, at: 100, &context)
        }
}

@inline(never) private func testSizeLimit(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory, _ limited: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0)
        // The process's limit cuts a write short, and past it there is a signal.
        try file.setSize(0, root, &context)
        moved("up to the limit", 1000, &context) { context throws(Failure) in
            try writeBytes(file, memory, at, 2000, at: 0, limited, &context)
        }
        do throws(Failure) {
            _ = try writeBytes(file, memory, at, 1, at: 1000, limited, &context)
            expect(false, "a write past the limit")
        } catch {
            expect(error == .overFileLimit, "past the limit")
        }
        do throws(Failure) {
            try file.setSize(1001, limited, &context)
            expect(false, "a size past the limit")
        } catch {
            expect(error == .overFileLimit, "a size past the limit")
        }
}

@inline(never) private func testAppends(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        // `O_APPEND` writes at the end, wherever the call says. `O_TRUNC` empties.
        let appending = try open(root, "b", .write | .append, &context)
        moved("an append", 10, &context) { context throws(Failure) in
            try writeBytes(appending, memory, at, 10, at: 0, root, &context)
        }
        expect(try file.status(&context).size == 1010, "appended at the end")
        moved("an append without a position", 10, &context) { context throws(Failure) in
            try writeBytes(appending, memory, at, 10, root, &context)
        }
        expect(try appending.seek(0, .current, &context) == 1020, "the offset is the end after an append")
        expectError(.EBADF, "a read of what is open to write", &context) { context throws(Failure) in
            _ = try read(appending, memory, back, 1, &context)
        }
        appending.end(&context)
        let emptied = try open(root, "b", .read, .truncate, &context)
        expect(try emptied.status(&context).size == 0, "O_TRUNC")
        expectError(.EBADF, "a write of what is open to read", &context) { context throws(Failure) in
            _ = try writeBytes(emptied, memory, at, 1, root, &context)
        }
        expectError(.EINVAL, "a size by what is open to read", &context) { context throws(Failure) in
            try emptied.setSize(0, root, &context)
        }
        emptied.end(&context)
}

@inline(never) private func testLong(
    _ file: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        // More than is held at once, in pieces, from a place that is in the middle of a page.
        do throws(Errno) {
            try fill(memory, at + 1, slotBytes, 9, &context)
            let buffers = try pieces(at + 1, slotBytes, 5)
            moved("a long write", slotBytes, &context) { context throws(Failure) in
                try write(file, memory, buffers, at: 3, root, &context)
            }
            try fill(memory, back, slotBytes + 1, 0, &context)
            let into = try pieces(back + 1, slotBytes, 3)
            moved("a long read", slotBytes, &context) { context throws(Failure) in
                try file.read(into: into, of: memory.space.object, at: 3, &context)
            }
            expect(try uniform(memory, back + 1, slotBytes, &context) == 9, "what was read is what was written")
        } catch {
            expect(false, "a long write")
        }
        let sub = try open(root, "sub", .read, &context)
        expectError(.EISDIR, "a read of a directory", &context) { context throws(Failure) in
            _ = try read(sub, memory, back, 10, &context)
        }
        sub.end(&context)
}

// MARK: Pipes

@inline(never) private func testPipe(
    _ top: borrowing Use<Vnode>, _ memory: borrowing Memory, _ context: inout Sleepable
) throws(Errno) {
    let table = try newTable()
    let root = try newCaller(top, table)
    let pipe = try makePipe(.none, root, &context)
    do throws(Failure) {
        let one = pipe.first.share(), other = pipe.second.share()
        try testPipeKind(one, other, root, memory, &context)
        try testPipeBadBuffers(one, other, root, memory, &context)
        try testFullPipe(one, other, root, memory, &context)
        try testPipePieces(one, other, root, memory, &context)
        // The reader has gone: what writes is told, and the signal is the call's to post.
        let broken = value(tally.broken)
        one.end(&context)
        let first: Use<File> = pipe.first
        first.end(&context)
        try testBrokenPipe(other, root, memory, broken, &context)
        other.end(&context)
    } catch {
        expect(false, "a pipe")
    }
    let second: Use<File> = pipe.second
    second.end(&context)
    table.end(&context)
}

@inline(never) private func testPipeKind(
    _ one: borrowing Use<File>, _ other: borrowing Use<File>, _ root: borrowing FileCaller,
    _ memory: borrowing Memory, _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        try files { () throws(Errno) in try fill(memory, at, 100, 3, &context) }
        moved("into a pipe", 100, &context) { context throws(Failure) in try writeBytes(other, memory, at, 100, root, &context) }
        expect(try one.status(&context).size == 100, "what there is to read")
        expect(try other.status(&context).size == 0, "nothing to read at the other end")
        expectError(.ESPIPE, "a seek of a pipe", &context) { context throws(Failure) in
            _ = try one.seek(0, .current, &context)
        }
        expectError(.ESPIPE, "a positioned read of a pipe", &context) { context throws(Failure) in
            _ = try read(one, memory, back, 1, at: 0, &context)
        }
        expectError(.EINVAL, "a size for a pipe", &context) { context throws(Failure) in
            try one.setSize(0, root, &context)
        }
}

@inline(never) private func testPipeBadBuffers(
    _ one: borrowing Use<File>, _ other: borrowing Use<File>, _ root: borrowing FileCaller,
    _ memory: borrowing Memory, _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
    let end = UInt(memoryStart + UInt64(workerCount) * memoryEach)
        expectError(.EFAULT, "a read into nothing", &context) { context throws(Failure) in
            _ = try read(one, memory, end, 50, &context)
        }
        expectError(.EFAULT, "a read into memory that ends", &context) { context throws(Failure) in
            _ = try read(one, memory, end - 10, 50, &context)
        }
        expectError(.EFAULT, "a write from memory that ends", &context) { context throws(Failure) in
            _ = try writeBytes(other, memory, end - 10, 50, root, &context)
        }
        expect(try one.status(&context).size == 100, "a bad buffer takes nothing out and puts nothing in")
        moved("part of it", 40, &context) { context throws(Failure) in try read(one, memory, back, 40, &context) }
        moved("the rest", 60, &context) { context throws(Failure) in try read(one, memory, back, 500, &context) }
        // Both ways.
        moved("the other way", 100, &context) { context throws(Failure) in try writeBytes(one, memory, at, 100, root, &context) }
        moved("and read", 100, &context) { context throws(Failure) in try read(other, memory, back, 500, &context) }

}

@inline(never) private func testFullPipe(
    _ one: borrowing Use<File>, _ other: borrowing Use<File>, _ root: borrowing FileCaller,
    _ memory: borrowing Memory, _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        one.object.setMode(.doNotWait)
        other.object.setMode(.doNotWait)
        expectError(.EAGAIN, "nothing there", &context) { context throws(Failure) in
            _ = try read(one, memory, back, 10, &context)
        }
        moved("as much as fits", 65536 - 100, &context) { context throws(Failure) in
            try writeBytes(other, memory, at, 65536 - 100, root, &context)
        }
        // At most `PIPE_BUF` goes in whole or not at all.
        expectError(.EAGAIN, "no room for all of 512", &context) { context throws(Failure) in
            _ = try writeBytes(other, memory, at, 512, root, &context)
        }
}

@inline(never) private func testPipePieces(
    _ one: borrowing Use<File>, _ other: borrowing Use<File>, _ root: borrowing FileCaller,
    _ memory: borrowing Memory, _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        let four = try files { () throws(Errno) in try pieces(at, 512, 4) }
        expectError(.EAGAIN, "no room for pieces of 512 together", &context) { context throws(Failure) in
            _ = try write(other, memory, four, at: nil, root, &context)
        }
        moved("a part of 513", 100, &context) { context throws(Failure) in try writeBytes(other, memory, at, 513, root, &context) }
        expectError(.EAGAIN, "full", &context) { context throws(Failure) in
            _ = try writeBytes(other, memory, at, 1, root, &context)
        }
        moved("some out", 1000, &context) { context throws(Failure) in try read(one, memory, back, 1000, &context) }
        let two = try files { () throws(Errno) in
            try fill(memory, at, 100, 4, &context)
            try fill(memory, at + 4096, 100, 4, &context)
            var two = try Buffers(capacity: 2)
            try two.append(range(at, 100))
            try two.append(range(at + 4096, 100))
            return two
        }
        moved("pieces of 200", 200, &context) { context throws(Failure) in
            try write(other, memory, two, at: nil, root, &context)
        }
}

@inline(never) private func testBrokenPipe(
    _ other: borrowing Use<File>, _ root: borrowing FileCaller, _ memory: borrowing Memory, _ broken: Int,
    _ context: inout Sleepable
) throws(Failure) {
    let at = part(0), back = part(1)
        expectError(.EPIPE, "no reader", &context) { context throws(Failure) in
            _ = try writeBytes(other, memory, at, 1, root, &context)
        }
        expectError(.EPIPE, "no reader of nothing", &context) { context throws(Failure) in
            _ = try writeBytes(other, memory, at, 0, root, &context)
        }
        expect(value(tally.broken) == broken + 2, "a broken pipe is told apart")
        moved("the end, for who reads", 0, &context) { context throws(Failure) in try read(other, memory, back, 10, &context) }
}

// MARK: Threads on every CPU

private enum Task: BitwiseCopyable { case files, appending, sequence, records, streamWriter, streamReader, floodWriter }

/// What all of one load's threads share.
private struct Load: Counted, ~Copyable {
    let references = RefCount()
    let memory: Use<AddressSpace>
    let top: Use<Vnode>
    let files: Use<DescriptorTable>
    let task: Task
    let isOver = Atomic<Bool>(false)
    /// Off while allocations fail: a write may then end in the middle.
    let checksContent = Atomic<Bool>(true)
    let next = Atomic<Int>(0)
    let seen: Table<Atomic<Int>>

    init(_ memory: borrowing Use<AddressSpace>, _ top: borrowing Use<Vnode>, _ files: borrowing Use<DescriptorTable>,
         _ task: Task) throws(Errno) {
        self.memory = memory.share()
        self.top = top.share()
        self.files = files.share()
        self.task = task
        var seen: Table<Atomic<Int>> = try Table(capacity: 256)
        for _ in 0..<256 { try seen.append(Atomic(0)) }
        self.seen = seen
    }
}

/// One thread of a load with what it needs.
private struct Worker: ~Copyable {
    let number: Int
    let memory: Memory
    let caller: FileCaller
    var state: UInt64

    var at: UInt { part(number) }

    mutating func draw(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(bound))
    }
}

private func fileName(_ index: Int) -> StaticString {
    switch index {
    case 0: "f0"
    case 1: "f1"
    default: "f2"
    }
}

/// Threads that open, dup, read, write, truncate and close the same few files and
/// descriptors. Every write is of one slot and one byte, so a read of a slot finds one byte.
@inline(never) private func useFiles(_ worker: inout Worker, _ load: borrowing Load, _ context: inout Sleepable) {
    while !load.isOver.load(ordering: .relaxed) {
        let what = worker.draw(16)
        do throws(Failure) {
            switch what {
            case 0, 1, 2: try openOne(&worker, &context)
            case 3, 4, 5: try changeDescriptors(&worker, what, &context)
            case 6, 7, 8: try writeSlot(&worker, load, &context)
            case 9, 10, 11: try readSlot(&worker, load, &context)
            case 12: try truncateOne(&worker, &context)
            case 13: try seekAndRead(&worker, &context)
            case 14: try forkOrRange(&worker, &context)
            default:
                if worker.draw(4) == 0 {
                    let none: Use<Vnode>? = nil
                    try unlink(from: none, fileName(worker.draw(fileCount)).bytes, .none, worker.caller, &context)
                }
            }
        } catch {
            // What the others have closed, a table that is full, and what failing
            // allocations say.
            switch number(error) {
            case Int(Errno.EBADF.rawValue), Int(Errno.ENOENT.rawValue), Int(Errno.EEXIST.rawValue),
                 Int(Errno.EMFILE.rawValue), Int(Errno.EINVAL.rawValue), Int(Errno.ENOSPC.rawValue): break
            case Int(Errno.ENOMEM.rawValue), Int(Errno.EFAULT.rawValue):
                if load.checksContent.load(ordering: .relaxed) {
                    expect(false, "no memory, and none was refused")
                }
            default:
                count(tally.failures)
                log("    open files: step \(what): error \(number(error))")
            }
        }
        expect(heldLocks().isEmpty, "a lock is left held")
    }
}

@inline(never)
private func changeDescriptors(_ worker: inout Worker, _ what: Int, _ context: inout Sleepable) throws(Failure) {
    let one = Descriptor(Int32(worker.draw(descriptorLimit))), other = Descriptor(Int32(worker.draw(descriptorLimit)))
    do throws(Errno) {
        switch what {
        case 3: _ = try worker.caller.files.object.duplicate(one, limit: descriptorLimit, &context)
        case 4: _ = try worker.caller.files.object.duplicate(one, onto: other, limit: descriptorLimit, &context)
        default: try worker.caller.files.object.close(one, &context)
        }
    } catch {
        throw .errno(error)
    }
}

@inline(never) private func openOne(_ worker: inout Worker, _ context: inout Sleepable) throws(Failure) {
    var mode: OpenMode = .read | .write
    var options = OpenOptions.create
    switch worker.draw(8) {
    case 0: mode = .read
    case 1: mode = .write
    case 2: options = options | .truncate
    case 3: options = options | .exclusive
    default: break
    }
    let file = try open(worker.caller, fileName(worker.draw(fileCount)), mode, options, &context)
    count(tally.opens)
    let flags = worker.draw(2) == 0 ? DescriptorFlags.none : .closeOnFork
    do throws(Errno) {
        _ = try worker.caller.files.object.enter(file, flags, limit: descriptorLimit, &context)
    } catch {
        throw .errno(error)
    }
}

@inline(never) private func someFile(_ worker: inout Worker, _ context: inout Sleepable) throws(Failure) -> Use<File> {
    do throws(Errno) {
        return try worker.caller.files.object.file(Descriptor(Int32(worker.draw(descriptorLimit))), .CAP_READ, &context)
    } catch {
        throw .errno(error)
    }
}

@inline(never) private func writeSlot(_ worker: inout Worker, _ load: borrowing Load, _ context: inout Sleepable)
    throws(Failure) {
    let file = try someFile(&worker, &context)
    let position = Int64(worker.draw(slotCount) * slotBytes)
    let tag = UInt8(1 + worker.draw(255)), number = 1 + worker.draw(5)
    var failure: Failure? = nil
    do throws(Errno) {
        try fill(worker.memory, worker.at, slotBytes, tag, &context)
        let buffers = try pieces(worker.at, slotBytes, number)
        do throws(Failure) {
            let done = try write(file, worker.memory, buffers, at: position, worker.caller, &context)
            if load.checksContent.load(ordering: .relaxed) { expect(done == slotBytes, "a short write") }
            count(tally.writes)
        } catch {
            failure = error
        }
    } catch {
        failure = .errno(error)
    }
    file.end(&context)
    if let failure { throw failure }
}

@inline(never) private func readSlot(_ worker: inout Worker, _ load: borrowing Load, _ context: inout Sleepable)
    throws(Failure) {
    let file = try someFile(&worker, &context)
    let position = Int64(worker.draw(slotCount) * slotBytes)
    var failure: Failure? = nil
    do throws(Failure) {
        let done = try read(file, worker.memory, worker.at, slotBytes, at: position, &context)
        count(tally.reads)
        if load.checksContent.load(ordering: .relaxed) {
            // A truncation cuts between slots, and a write is seen as a whole.
            expect(done == 0 || done == slotBytes, "a part of a slot")
            do throws(Errno) {
                expect(try uniform(worker.memory, worker.at, done, &context) != nil, "a torn write")
            } catch {
                failure = .errno(error)
            }
        }
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
}

@inline(never) private func truncateOne(_ worker: inout Worker, _ context: inout Sleepable) throws(Failure) {
    let file = try someFile(&worker, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        try file.setSize(Int64(worker.draw(slotCount) * slotBytes), worker.caller, &context)
        count(tally.truncations)
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
}

/// The offset is shared with whoever has the same file.
@inline(never) private func seekAndRead(_ worker: inout Worker, _ context: inout Sleepable) throws(Failure) {
    let file = try someFile(&worker, &context)
    var failure: Failure? = nil
    do throws(Failure) {
        _ = try file.seek(Int64(worker.draw(slotCount) * slotBytes), .set, &context)
        _ = try read(file, worker.memory, worker.at, 1 + worker.draw(10000), &context)
        _ = try file.status(&context)
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
}

@inline(never) private func forkOrRange(_ worker: inout Worker, _ context: inout Sleepable) throws(Failure) {
    do throws(Errno) {
        switch worker.draw(4) {
        case 0:
            let child = try worker.caller.files.object.fork(&context)
            child.object.execute(&context)
            child.end(&context)
        case 1: try worker.caller.files.object.closeRange(UInt32(8 + worker.draw(8)), 100, &context)
        case 2: worker.caller.files.object.closeFrom(Int32(12), &context)
        default: try worker.caller.files.object.limitRights(
            Descriptor(Int32(worker.draw(descriptorLimit))), .CAP_READ, &context)
        }
    } catch {
        throw .errno(error)
    }
}

/// Appends of records of one byte each, which is the thread's: none is lost, and none is cut
/// by another. The first thread's are longer than what is held at once.
private func recordBytes(_ number: Int) -> Int { number == 0 ? 70_000 : 5_000 }
private func recordCount(_ number: Int) -> Int { number == 0 ? 1 : 6 }

@inline(never) private func append(_ worker: inout Worker, _ context: inout Sleepable) {
    do throws(Failure) {
        let file = try open(worker.caller, "appended", .write | .append, .create, &context)
        do throws(Errno) {
            let size = recordBytes(worker.number)
            try fill(worker.memory, worker.at, size, UInt8(worker.number + 1), &context)
            for round in 0..<recordCount(worker.number) {
                let buffers = try pieces(worker.at, size, 1 + round % 3)
                moved("an append under load", size, &context) { context throws(Failure) in
                    try write(file, worker.memory, buffers, at: round & 1 == 0 ? nil : 0, worker.caller, &context)
                }
            }
        } catch {
            expect(false, "appending")
        }
        file.end(&context)
    } catch {
        expect(false, "a file to append to")
    }
}

/// All read one file through one offset, a block at a time: each block is read once.
@inline(never) private func readInTurn(_ worker: inout Worker, _ load: borrowing Load, _ context: inout Sleepable) {
    do throws(Errno) {
        let file = try worker.caller.files.object.file(Descriptor(0), .CAP_READ, &context)
        do throws(Failure) {
            while true {
                let done: Int
                if worker.draw(2) == 0 {
                    done = try read(file, worker.memory, worker.at, 512, &context)
                } else {
                    let buffers = try? pieces(worker.at, 512, 2)
                    switch buffers {
                    case .some(let buffers):
                        done = try file.read(into: buffers, of: worker.memory.space.object, &context)
                    case .none:
                        expect(false, "no buffers")
                        done = 0
                    }
                }
                if done == 0 { break }
                expect(done == 512, "a part of a block")
                let block = try memoryWord(worker.memory, worker.at, &context)
                if block >= 1 && block <= UInt32(sequenceBlocks) {
                    load.seen[Int(block) - 1].wrappingAdd(1, ordering: .relaxed)
                } else {
                    expect(false, "no block")
                }
            }
        } catch {
            expect(false, "reading in turn")
        }
        file.end(&context)
    } catch {
        expect(false, "reading in turn")
    }
}

@inline(never)
private func memoryWord(_ memory: borrowing Memory, _ at: UInt, _ context: inout Sleepable) throws(Failure) -> UInt32 {
    do throws(Errno) {
        return try memory.space.object.fetch(UInt32.self, UserInput(truncatingIfNeeded: at), &context)
    } catch {
        throw .errno(error)
    }
}

/// Pipes. The descriptors: 0 is the end that is read, 1 the end that is written.
/// Every record has this size, which the pipe's room is no multiple of, and is read as a
/// whole: one that went in as parts may then have another's bytes within it.
private var recordUnit: Int { 384 }
private var recordsEach: Int { 300 }
private var floodWrites: Int { 6 }
private var floodBytes: Int { 70_000 }
private var writerThreads: Int { 3 }

@inline(never)
private func pipeEnd(_ worker: borrowing Worker, _ number: Int32, _ context: inout Sleepable) throws(Errno) -> Use<File> {
    try worker.caller.files.object.file(Descriptor(number), .none, &context)
}

/// Writes of less than `PIPE_BUF`, each of one byte.
@inline(never) private func writeRecords(_ worker: inout Worker, _ load: borrowing Load, _ context: inout Sleepable) {
    do throws(Errno) {
        let file = try pipeEnd(worker, 1, &context)
        let tag = UInt8(worker.number + 1)
        try fill(worker.memory, worker.at, 512, tag, &context)
        for _ in 0..<recordsEach {
            let size = recordUnit
            do throws(Failure) {
                let buffers = try? pieces(worker.at, size, 1 + worker.draw(3))
                switch buffers {
                case .some(let buffers):
                    let done = try write(file, worker.memory, buffers, at: nil, worker.caller, &context)
                    expect(done == size, "a record is cut")
                    load.seen[Int(tag)].wrappingAdd(done, ordering: .relaxed)
                case .none: expect(false, "no buffers")
                }
            } catch {
                expect(false, "a record")
            }
        }
        file.end(&context)
    } catch {
        expect(false, "writing records")
    }
}

/// Large writes, which other writes may be mixed with.
@inline(never) private func writeFlood(_ worker: inout Worker, _ load: borrowing Load, _ context: inout Sleepable) {
    do throws(Errno) {
        let file = try pipeEnd(worker, 1, &context)
        let tag = UInt8(worker.number + 1)
        try fill(worker.memory, worker.at, floodBytes, tag, &context)
        // A write that the last reader's close cuts off says how far it got, as on stock, and
        // only the next one fails.
        var isShort = false
        for round in 0..<floodWrites {
            do throws(Failure) {
                let buffers = try? pieces(worker.at, floodBytes, 1 + round % 3)
                switch buffers {
                case .some(let buffers):
                    let done = try write(file, worker.memory, buffers, at: nil, worker.caller, &context)
                    expect(!isShort, "a write after a short one of a pipe")
                    isShort = done != floodBytes
                    load.seen[Int(tag)].wrappingAdd(done, ordering: .relaxed)
                case .none: expect(false, "no buffers")
                }
            } catch {
                // The readers close early in one round.
                expect(error == .errno(.EPIPE), "a long write of a pipe")
                break
            }
        }
        file.end(&context)
    } catch {
        expect(false, "writing much")
    }
}

/// Reads to the end, or `most` times. Counts every byte by its value, from 128 on; with
/// `isRecords` each unit is of one byte.
@inline(never) private func readStream(
    _ worker: inout Worker, _ load: borrowing Load, isRecords: Bool, _ context: inout Sleepable
) {
    do throws(Errno) {
        let file = try pipeEnd(worker, 0, &context)
        // The writers of records fill the pipe first, so that they meet a full one.
        if isRecords { sleep(milliseconds: 100, &context) }
        do throws(Failure) {
            while true {
                // A bad buffer now and then takes nothing out.
                if worker.draw(16) == 0 {
                    let end = UInt(memoryStart + UInt64(workerCount) * memoryEach)
                    do throws(Failure) {
                        let done = try read(file, worker.memory, end, recordUnit, &context)
                        expect(done == 0, "a read into nothing")
                        break
                    } catch {
                        expect(error == .errno(.EFAULT), "a read into nothing")
                        count(tally.faults)
                    }
                }
                let size = isRecords ? recordUnit * (1 + worker.draw(8)) : 1 + worker.draw(9000)
                let done = try read(file, worker.memory, worker.at, size, &context)
                if done == 0 { break }
                expect(!isRecords || done % recordUnit == 0, "a part of a unit")
                try tallyBytes(worker.memory, worker.at, done, load, isRecords: isRecords, &context)
            }
        } catch {
            expect(false, "reading a pipe")
        }
        file.end(&context)
    } catch {
        expect(false, "reading a pipe")
    }
}

@inline(never) private func tallyBytes(
    _ memory: borrowing Memory, _ at: UInt, _ total: Int, _ load: borrowing Load, isRecords: Bool,
    _ context: inout Sleepable
) throws(Failure) {
    var block = InlineArray<384, UInt8>(repeating: 0)
    var done = 0
    while done < total {
        let size = min(384, total - done)
        var elements = block.mutableSpan
        var bytes = elements.mutableBytes
        do throws(Errno) {
            try memory.space.object.copyIn(range(at + UInt(done), size), into: &bytes, &context)
        } catch {
            throw .errno(error)
        }
        var index = 0
        while index < size {
            var next = index + 1
            while next < size && block[next] == block[index] { next += 1 }
            if isRecords { expect(index == 0 && next == size, "a torn record") }
            if block[index] >= 1 && block[index] < 128 {
                load.seen[128 + Int(block[index])].wrappingAdd(next - index, ordering: .relaxed)
            } else {
                expect(false, "a byte that nobody wrote")
            }
            index = next
        }
        done += size
    }
}

private enum FileWorker: ThreadBody {
    static func run(_ load: consuming Ref<Load>, _ context: inout Sleepable) {
        let number = load.object.next.wrappingAdd(1, ordering: .relaxed).oldValue
        do throws(Errno) {
            let memory = Memory(sharing: load.object.memory)
            memory.enter()
            var worker = Worker(
                number: number, memory: memory, caller: try newCaller(load.object.top, load.object.files),
                state: UInt64(number + 1) &* 0x9e37_79b9_7f4a_7c15)
            switch load.object.task {
            case .files: useFiles(&worker, load.object, &context)
            case .appending: append(&worker, &context)
            case .sequence: readInTurn(&worker, load.object, &context)
            case .records:
                if number < writerThreads {
                    writeRecords(&worker, load.object, &context)
                } else {
                    readStream(&worker, load.object, isRecords: true, &context)
                }
            case .streamWriter, .streamReader, .floodWriter:
                if number < writerThreads {
                    writeFlood(&worker, load.object, &context)
                } else if load.object.task == .floodWriter {
                    // Readers that go after a few reads, under writers that have more.
                    readFew(&worker, &context)
                } else {
                    readStream(&worker, load.object, isRecords: false, &context)
                }
            }
            worker.memory.leave()
            worker.memory.end(&context)
        } catch {
            expect(false, "no memory for a worker")
        }
    }
}

extension Memory {
    init(sharing space: borrowing Use<AddressSpace>) { self.space = space.share() }
}

@inline(never) private func readFew(_ worker: inout Worker, _ context: inout Sleepable) {
    do throws(Errno) {
        let file = try pipeEnd(worker, 0, &context)
        for _ in 0..<4 {
            do throws(Failure) { _ = try read(file, worker.memory, worker.at, 5000, &context) } catch {
                expect(false, "a read before the close")
            }
        }
        file.end(&context)
    } catch {
        expect(false, "reading a pipe")
    }
}

@inline(never) private func spawnAll(_ load: borrowing Ref<Load>, _ count: Int, _ context: inout Sleepable,
                      _ then: (inout Sleepable) -> Void) throws(Errno) {
    if count == 0 { return then(&context) }
    let thread = try spawn(FileWorker.self, load.share(), ThreadName("open", count), priority: 120, &context)
    do throws(Errno) {
        try spawnAll(load, count - 1, &context, then)
    } catch {
        load.object.isOver.store(true, ordering: .relaxed)
        thread.join(&context)
        throw error
    }
    thread.join(&context)
}

private func newLoad(
    _ memory: borrowing Memory, _ top: borrowing Use<Vnode>, _ files: borrowing Use<DescriptorTable>, _ task: Task
) throws(Errno) -> Ref<Load> {
    guard let load = Ref(try Load(memory.space, top, files, task)) else { throw .ENOMEM }
    return load
}

@inline(never) private func endLoad(_ load: consuming Ref<Load>, _ context: inout Sleepable) {
    let memory = load.object.memory.share(), top = load.object.top.share(), files = load.object.files.share()
    _ = consume load
    // The load's own uses are dropped with it.
    memory.end(&context)
    top.end(&context)
    files.end(&context)
}

@inline(never) private func sleep(milliseconds: UInt64, _ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000 * milliseconds, &context)
}

@inline(never) private func testFileLoad(
    _ mount: borrowing Ref<Mount>, _ memory: borrowing Memory, _ top: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Errno) {
    let table = try newTable()
    let load = try newLoad(memory, top, table, .files)
    mount.object[volumeOf: TreeFs.self].isRough.store(true, ordering: .relaxed)
    try spawnAll(load, workerCount, &context) { context in
        sleep(milliseconds: 1000, &context)
        load.object.checksContent.store(false, ordering: .relaxed)
        failAllocations(11, every: true)
        sleep(milliseconds: 300, &context)
        failAllocations(0)
        load.object.isOver.store(true, ordering: .relaxed)
    }
    mount.object[volumeOf: TreeFs.self].isRough.store(false, ordering: .relaxed)
    log("    \(value(tally.opens)) opens, \(value(tally.writes)) writes, \(value(tally.reads)) reads, \(value(tally.truncations)) truncations")
    expect(value(tally.opens) > 0 && value(tally.writes) > 0 && value(tally.reads) > 0 && value(tally.truncations) > 0,
           "a load that did nothing")
    endLoad(load, &context)
    table.end(&context)
}

/// The records are there, each whole.
@inline(never) private func checkAppended(
    _ caller: borrowing FileCaller, _ memory: borrowing Memory, _ context: inout Sleepable
) {
    do throws(Failure) {
        let file = try open(caller, "appended", .read, &context)
        var total = 0
        for number in 0..<workerCount { total += recordBytes(number) * recordCount(number) }
        expect(try file.status(&context).size == UInt64(total), "an append is lost")
        var at = 0
        var found = InlineArray<8, Int>(repeating: 0)
        while at < total {
            let first = try read(file, memory, part(0), 1, at: Int64(at), &context)
            let tag = try memoryWord(memory, part(0), &context) & 0xff
            if first != 1 || tag < 1 || tag > UInt32(workerCount) {
                expect(false, "no record")
                break
            }
            let number = Int(tag) - 1, size = recordBytes(number)
            let done = try read(file, memory, part(0), size, at: Int64(at), &context)
            do throws(Errno) {
                let found = try uniform(memory, part(0), size, &context)
                expect(done == size && found == UInt8(tag), "a record is cut")
            } catch {
                expect(false, "a record")
            }
            found[number] += 1
            at += size
        }
        for number in 0..<workerCount { expect(found[number] == recordCount(number), "not every record") }
        file.end(&context)
    } catch {
        expect(false, "what was appended")
    }
}

@inline(never) private func testAppendAndSequence(
    _ mount: borrowing Ref<Mount>, _ memory: borrowing Memory, _ top: borrowing Use<Vnode>, _ context: inout Sleepable
) throws(Errno) {
    let table = try newTable()
    let caller = try newCaller(top, table)
    mount.object[volumeOf: TreeFs.self].isRough.store(true, ordering: .relaxed)
    let appending = try newLoad(memory, top, table, .appending)
    try spawnAll(appending, workerCount, &context) { _ in }
    endLoad(appending, &context)
    checkAppended(caller, memory, &context)

    do throws(Failure) {
        let file = try open(caller, "sequence", .read | .write, .create, &context)
        for block in 0..<sequenceBlocks {
            do throws(Errno) {
                try memory.space.object.store(UInt32(block + 1), to: UserOutput(truncatingIfNeeded: part(0)), &context)
            } catch {
                expect(false, "a number")
            }
            moved("a block", 512, &context) { context throws(Failure) in
                try writeBytes(file, memory, part(0), 512, caller, &context)
            }
        }
        _ = try file.seek(0, .set, &context)
        do throws(Errno) {
            _ = try table.object.enter(file, .none, limit: descriptorLimit, &context)
        } catch {
            expect(false, "a descriptor")
        }
    } catch {
        expect(false, "a file to read in turn")
    }
    let turns = try newLoad(memory, top, table, .sequence)
    try spawnAll(turns, workerCount, &context) { _ in }
    for block in 0..<sequenceBlocks {
        expect(turns.object.seen[block].load(ordering: .relaxed) == 1, "a block not read once")
    }
    endLoad(turns, &context)
    mount.object[volumeOf: TreeFs.self].isRough.store(false, ordering: .relaxed)
    table.end(&context)
}

/// One pipe with several writers and readers.
@inline(never) private func runPipe(
    _ memory: borrowing Memory, _ top: borrowing Use<Vnode>, _ task: Task, _ context: inout Sleepable
) throws(Errno) {
    let table = try newTable()
    let caller = try newCaller(top, table)
    let pipe = try makePipe(.none, caller, &context)
    let ends: Use<File> = pipe.first
    _ = try table.object.enter(ends, .none, limit: descriptorLimit, &context)
    let other: Use<File> = pipe.second
    _ = try table.object.enter(other, .none, limit: descriptorLimit, &context)
    let load = try newLoad(memory, top, table, task)
    try spawnAll(load, workerCount, &context) { context in
        // The writers have the last uses of the end that they write once it is closed here,
        // and the readers that of theirs.
        sleep(milliseconds: 100, &context)
        do throws(Errno) {
            try table.object.close(Descriptor(1), &context)
            if task == .floodWriter { try table.object.close(Descriptor(0), &context) }
        } catch {
            expect(false, "closing a pipe's end")
        }
    }
    if task != .floodWriter {
        for tag in 1...writerThreads {
            let written = load.object.seen[tag].load(ordering: .relaxed)
            expect(written > 0 && written == load.object.seen[128 + tag].load(ordering: .relaxed), "bytes of a pipe are lost")
        }
    }
    endLoad(load, &context)
    table.end(&context)
}

// MARK: All of it

/// What must be back.
private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

@inline(never) private func isAllBack(_ before: (frames: UInt64, items: UInt64), _ context: inout Sleepable) -> Bool {
    var now = before
    for _ in 0..<200 {
        finishDropped(&context)
        now = outstanding()
        if now.frames == before.frames && now.items == before.items { return true }
        sleep(milliseconds: 10, &context)
    }
    log("    before: \(before.frames) frames, \(before.items) items; after: \(now.frames) and \(now.items)")
    return false
}

/// One pass over a mount of its own, which is unmounted at the end: nothing may be left.
@inline(never) private func pass(_ type: borrowing Ref<FileSystemType>, _ context: inout Sleepable) throws(Errno) {
    var before = value(tally.failures)
    let none: Use<Vnode>? = nil
    let mount = try addMount(try Mount(TreeFs.self, type.share(), try TreeFs.Volume(), number: 20), on: none, &context)
    let top: Use<Vnode>
    do throws(Refusal) { top = try mount.object.vnode(treeRootNumber, .none, &context) } catch { throw .EBUSY }
    let memory = try Memory(&context)
    memory.enter()
    try testDescriptors(top, &context)
    report("descriptors", value(tally.failures) == before)
    before = value(tally.failures)
    try testOpen(top, &context)
    try testBytes(top, memory, &context)
    report("open, read, write and seek", value(tally.failures) == before)
    before = value(tally.failures)
    try testPipe(top, memory, &context)
    report("a pipe", value(tally.failures) == before)
    before = value(tally.failures)
    try testAppendAndSequence(mount, memory, top, &context)
    report("appends and a shared offset under load", value(tally.failures) == before)
    before = value(tally.failures)
    try testFileLoad(mount, memory, top, &context)
    report("open files under load", value(tally.failures) == before)
    before = value(tally.failures)
    try runPipe(memory, top, .records, &context)
    try runPipe(memory, top, .streamWriter, &context)
    let broken = value(tally.broken)
    try runPipe(memory, top, .floodWriter, &context)
    expect(value(tally.broken) > broken && value(tally.faults) > 0, "a load of pipes that did not get there")
    report("pipes under load", value(tally.failures) == before)
    before = value(tally.failures)

    finishDropped(&context)
    var ranges = 0
    mount.object.forEachVnode(&context) { vnode, context in ranges += vnode.object.rangesInUse(&context) }
    expect(ranges == 0, "a range is left")
    memory.leave()
    memory.end(&context)
    top.end(&context)
    finishDropped(&context)
    try removeMount(mount, isForced: false, &context)
}

/// Not inlined, as `testUsesAndOwners`. `seed` is the random preemption of the whole boot,
/// which is put back.
@inline(never) func testOpenFileLayer(seed: UInt64, _ context: inout Sleepable) {
    setPreemptSeed(seed == 0 ? 0x0f11e5 : seed)
    do throws(Errno) {
        guard let type = Ref(FileSystemType(TreeFs.self)) else { throw .ENOMEM }
        let nodes = value(treeCounts.nodes) - value(treeCounts.endedNodes)
        // What stays after a first pass is not counted against this test.
        try pass(type, &context)
        sleep(milliseconds: 100, &context)
        finishDropped(&context)
        let before = outstanding()
        try pass(type, &context)
        report("nothing is left of the open files", isAllBack(before, &context)
            && value(treeCounts.nodes) - value(treeCounts.endedNodes) == nodes && value(treeCounts.failures) == 0)
    } catch {
        log("    open files: error \(error.rawValue)")
        report("open files under load", false)
    }
    setPreemptSeed(seed)
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
