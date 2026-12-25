// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Archive
import Core
import KernelFoundation
import Security
import Synchronization
import TmpFs
import Vfs

// `tmpfs` through the layer's public calls (docs/lld/vnode-layer.md, Tests): the root against
// its archive, random calls against a plain model of a tree of names, data with holes, the
// limits, and threads that change the same few directories while memory runs out and the
// mount is taken away. At the end nothing is left.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private struct Counts: ~Copyable {
    let failures = Atomic<Int>(0)
    let done = Atomic<Int>(0)
    let refused = Atomic<Int>(0)
}
private let counts = Counts()

// What calls the kernel, or logs, is not inlined into the tests: a test would have the locals
// of every call in its frame, and a kernel stack has 16 KiB.

@inline(never) private func failed(_ what: StaticString, _ detail: Int = 0) {
    if counts.failures.wrappingAdd(1, ordering: .relaxed).oldValue < 20 { log("    tmpfs: \(what) (\(detail))") }
}
@inline(never) private func expect(_ isRight: Bool, _ what: StaticString, _ detail: Int = 0) {
    if !isRight { failed(what, detail) }
}
private func failureCount() -> Int { counts.failures.load(ordering: .relaxed) }

private struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var word = state
        word = (word ^ word >> 30) &* 0xbf58_476d_1ce4_e5b9
        word = (word ^ word >> 27) &* 0x94d0_49bb_1331_11eb
        return word ^ word >> 31
    }
    mutating func below(_ count: Int) -> Int { Int(next() % UInt64(count)) }
}

/// A path as a call takes it, put together piece by piece.
private struct PathOf<let capacity: Int> {
    var bytes = InlineArray<capacity, UInt8>(repeating: 0)
    var count = 0

    init() {}
    init(_ text: StaticString) { add(text) }
    mutating func add(_ byte: UInt8) {
        bytes[count] = byte
        count += 1
    }
    mutating func add(_ text: StaticString) {
        let from = text.bytes
        for index in 0..<from.byteCount { add(from.load(fromByteOffset: index, as: UInt8.self)) }
    }
    mutating func add(_ byte: UInt8, times: Int) {
        for _ in 0..<times { add(byte) }
    }
    var span: RawSpan {
        @_lifetime(borrow self) borrowing get { bytes.span.bytes.extracting(0..<count) }
    }
}

private typealias Text = PathOf<600>
/// A short one, for the threads: their stacks are what a test measures.
private typealias ShortText = PathOf<8>

private func errnoOf(_ failure: Failure) -> Int {
    if case .errno(let errno) = failure { return Int(errno.rawValue) }
    return -1
}
private func code(_ errno: Errno) -> Int { Int(errno.rawValue) }

/// 0, or the number of the error.
private func result(_ body: () throws(Failure) -> Void) -> Int {
    do throws(Failure) {
        try body()
        return 0
    } catch {
        return errnoOf(error)
    }
}

/// The bytes of a path in the source.
@_lifetime(immortal)
private func str(_ text: StaticString) -> RawSpan { text.bytes }

// MARK: Calls

private typealias Start = Use<Vnode>?

@inline(never) private func open(
    _ caller: borrowing FileCaller, _ path: RawSpan, _ options: WalkOptions, _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    try walk(from: nil, path, options, caller, &context)
}

@inline(never)
private func makeDirectory(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable) -> Int {
    result { () throws(Failure) in try createDirectory(from: nil, path, mode: 0o777, caller, &context).end(&context) }
}

@inline(never)
private func makeFile(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable) -> Int {
    result { () throws(Failure) in
        try openOrCreate(from: nil, path, mode: 0o666, .exclusive, caller, &context).take().end(&context)
    }
}

@inline(never) private func makeSymbolic(
    _ caller: borrowing FileCaller, _ target: RawSpan, _ path: RawSpan, _ context: inout Sleepable
) -> Int {
    result { () throws(Failure) in
        try createSymbolicLink(to: target, from: nil, path, caller, &context).end(&context)
    }
}

@inline(never)
private func makeLink(_ caller: borrowing FileCaller, _ source: RawSpan, _ path: RawSpan, _ context: inout Sleepable) -> Int {
    result { () throws(Failure) in try createLink(from: nil, source, to: nil, path, .none, caller, &context) }
}

@inline(never) private func remove(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable) -> Int {
    result { () throws(Failure) in try unlink(from: nil, path, .none, caller, &context) }
}

@inline(never)
private func removeEmpty(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable) -> Int {
    result { () throws(Failure) in try removeDirectory(from: nil, path, .none, caller, &context) }
}

@inline(never)
private func move(_ caller: borrowing FileCaller, _ from: RawSpan, _ to: RawSpan, _ context: inout Sleepable) -> Int {
    result { () throws(Failure) in try rename(from: nil, from, to: nil, to, .none, caller, &context) }
}

/// A step under the vnode's lock, in the write section, as often as it asks to be made again.
@inline(never) private func changing(
    _ vnode: borrowing Use<Vnode>, _ context: inout Sleepable,
    _ body: (inout LockedVnode, inout Sleepable) throws(Refusal) -> Void
) -> Int {
    let mount = vnode.object.mount.share()
    for _ in 0..<1000 {
        do throws(Refusal) {
            try mount.object.withWrites(&context) { (context) throws(Refusal) in
                try vnode.object.withExclusive(&context) { (locked, context) throws(Refusal) in
                    try body(&locked, &context)
                }
            }
            return 0
        } catch {
            if case .errno(let errno) = error { return code(errno) }
        }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
    }
    return code(.ENOMEM)
}

@inline(never) private func truncate(_ file: borrowing Use<Vnode>, _ size: UInt64, _ context: inout Sleepable) -> Int {
    changing(file, &context) { (locked, context) throws(Refusal) in try locked.truncate(to: size, &context) }
}

/// The byte that a test writes at `offset` with `seed`: never 0, so that a hole shows.
private func pattern(_ seed: UInt8, _ offset: Int) -> UInt8 {
    UInt8((offset &+ Int(seed) &* 7) % 251) &+ 1
}

/// Writes `count` bytes of the pattern at `offset`, in pieces of at most 512. 0 or an error.
@inline(never) private func put(
    _ file: borrowing Use<Vnode>, at offset: UInt64, count: Int, seed: UInt8, _ context: inout Sleepable
) -> Int {
    var chunk = InlineArray<512, UInt8>(repeating: 0)
    var done = 0
    while done < count {
        let size = min(chunk.count, count - done)
        for index in 0..<size { chunk[index] = pattern(seed, Int(offset) + done + index) }
        var span = chunk.mutableSpan
        var all = span.mutableBytes
        var part = all._mutatingExtracting(0..<size)
        var mover = DataMover(&part)
        while mover.remaining > 0 {
            let error = changing(file, &context) { (locked, context) throws(Refusal) in
                try locked.write(at: offset + UInt64(done + mover.moved), &mover, &context)
            }
            if error != 0 { return error }
        }
        done += size
    }
    return 0
}

/// Up to 512 bytes from `offset`. Returns how many there were.
@inline(never) private func get(
    _ file: borrowing Use<Vnode>, at offset: UInt64, into buffer: inout InlineArray<512, UInt8>, count: Int,
    _ context: inout Sleepable
) -> Int {
    var span = buffer.mutableSpan
    var all = span.mutableBytes
    var part = all._mutatingExtracting(0..<count)
    var mover = DataMover(&part)
    let done: Void? = file.object.withShared(&context) { locked, context in
        do throws(Refusal) { try locked.read(at: offset, &mover, &context) } catch { failed("a read is refused") }
    }
    _ = done
    return mover.moved
}

@inline(never) private func status(_ file: borrowing Use<Vnode>, _ context: inout Sleepable) -> FileStatus {
    var found = FileStatus(.file, mode: 0, links: 0, owner: 0, group: 0, id: 0, volume: 0, size: 0, blocks: 0,
                           blockSize: 0)
    file.object.withShared(&context) { locked, context in
        do throws(Refusal) { found = try locked.status(&context) } catch { failed("no status") }
    }
    return found
}

/// The names of a directory, a buffer at a time. `each` gets each name, its number and kind.
@inline(never) private func list(
    _ directory: borrowing Use<Vnode>, _ context: inout Sleepable,
    _ each: (RawSpan, UInt64, VnodeKind) -> Void
) -> Int {
    var cookie: UInt64 = 0
    var isAtEnd = false
    var total = 0
    while !isAtEnd {
        var buffer = InlineArray<320, UInt8>(repeating: 0)
        var span = buffer.mutableSpan
        var used = 0
        var isRefused = false
        directory.object.withShared(&context) { locked, context in
            var entries = DirectoryEntries(span.mutableBytes, stockLimit: 4096)
            do throws(Refusal) {
                isAtEnd = try locked.readDirectory(from: cookie, &entries, &context)
            } catch {
                isRefused = true
            }
            used = entries.used
        }
        if isRefused || (used == 0 && !isAtEnd) { return -1 }
        DirectoryEntries.forEach(in: buffer.span.bytes.extracting(0..<used)) { name, id, kind, next in
            each(name, id, kind)
            total += 1
            cookie = next
        }
    }
    return total
}

// MARK: A mount of a test's own

private struct Fixture: ~Copyable {
    let mount: Ref<Mount>
    var top: Use<Vnode>
    var caller: FileCaller
}

@inline(never) private func newFixture(
    _ files: borrowing Use<DescriptorTable>, _ options: Options, _ number: UInt64, _ context: inout Sleepable
) throws(Errno) -> Fixture {
    let mount = try mountTmpFs(options, on: nil, number: number, &context)
    do throws(Errno) {
        let top = try tmpFsRoot(mount.object, &context)
        do throws(Errno) {
            let caller = try rootCaller(top, files)
            return Fixture(mount: mount, top: top, caller: caller)
        } catch {
            top.end(&context)
            throw error
        }
    } catch {
        try removeMount(mount, isForced: true, &context)
        throw error
    }
}

@inline(never) private func end(_ fixture: consuming Fixture, _ context: inout Sleepable) {
    let mount = fixture.mount.share()
    _ = consume fixture
    // The caller's directories are dropped, and end on the ender.
    finishDropped(&context)
    do throws(Errno) { try removeMount(mount, isForced: true, &context) } catch { failed("no unmount", code(error)) }
    finishDropped(&context)
}

// MARK: The root and its archive

private func isText(_ bytes: RawSpan, _ expected: StaticString) -> Bool {
    let text = expected.bytes
    if bytes.byteCount != text.byteCount { return false }
    for index in 0..<text.byteCount
    where bytes.load(fromByteOffset: index, as: UInt8.self) != text.load(fromByteOffset: index, as: UInt8.self) {
        return false
    }
    return true
}

private func same(_ one: RawSpan, _ other: RawSpan) -> Bool {
    if one.byteCount != other.byteCount { return false }
    for index in 0..<one.byteCount
    where one.load(fromByteOffset: index, as: UInt8.self) != other.load(fromByteOffset: index, as: UInt8.self) {
        return false
    }
    return true
}

private func entryPath(
    _ entry: borrowing ArchiveEntry, _ buffer: inout InlineArray<1024, UInt8>, ofTarget: Bool = false
) -> Int {
    var span = buffer.mutableSpan
    var bytes = span.mutableBytes
    do throws(ArchiveError) {
        return ofTarget ? try entry.linkPath(into: &bytes) : try entry.path(into: &bytes)
    } catch {
        failed("a name of the archive")
        return 0
    }
}

/// Whether a later entry has the same name, and so is what is there.
private func isReplaced(_ archive: RawSpan, _ name: RawSpan, after number: Int) -> Bool {
    var reader = ArchiveReader(archive)
    var at = 0
    var buffer = InlineArray<1024, UInt8>(repeating: 0)
    do throws(ArchiveError) {
        while let entry = try reader.next() {
            let count = entryPath(entry, &buffer)
            if at > number && same(buffer.span.bytes.extracting(0..<count), name) { return true }
            at += 1
        }
    } catch {
        failed("the archive cannot be read twice")
    }
    return false
}

@inline(never) private func compareContents(_ file: borrowing Use<Vnode>, _ data: RawSpan, _ context: inout Sleepable) {
    var buffer = InlineArray<512, UInt8>(repeating: 0)
    var offset = 0
    while offset < data.byteCount {
        let count = min(512, data.byteCount - offset)
        expect(get(file, at: UInt64(offset), into: &buffer, count: count, &context) == count, "a short read", offset)
        for index in 0..<count where buffer[index] != data.load(fromByteOffset: offset + index, as: UInt8.self) {
            failed("a byte of the archive's file", offset + index)
            return
        }
        offset += count
    }
}

@inline(never) private func compare(
    _ entry: borrowing ArchiveEntry, _ name: RawSpan, _ caller: borrowing FileCaller, _ context: inout Sleepable
) {
    let found: Use<Vnode>
    do throws(Failure) {
        found = try open(caller, name, .noFollow, &context)
    } catch {
        return failed("an entry of the archive is not there", errnoOf(error))
    }
    let what = status(found, &context)
    switch entry.kind {
    case .hardLink:
        var buffer = InlineArray<1024, UInt8>(repeating: 0)
        let count = entryPath(entry, &buffer, ofTarget: true)
        do throws(Failure) {
            let target = try open(caller, buffer.span.bytes.extracting(0..<count), .noFollow, &context)
            expect(target.object.id == found.object.id && what.links >= 2, "a link to another file")
            target.end(&context)
        } catch {
            failed("a link's target is not there", errnoOf(error))
        }
    default:
        expect(what.mode == entry.mode, "a mode", Int(what.mode))
        expect(what.owner == entry.user && what.group == entry.group, "an owner", Int(what.owner))
        expect(what.modified.seconds == entry.modified.seconds
               && what.modified.nanoseconds == entry.modified.nanoseconds, "a time", Int(what.modified.seconds))
        compareKind(entry, found, what, &context)
    }
    found.end(&context)
}

@inline(never) private func compareKind(
    _ entry: borrowing ArchiveEntry, _ found: borrowing Use<Vnode>, _ what: FileStatus, _ context: inout Sleepable
) {
    switch entry.kind {
    case .file:
        expect(what.kind == .file && what.size == UInt64(entry.data.byteCount), "a file's size", Int(what.size))
        compareContents(found, entry.data, &context)
    case .directory: expect(what.kind == .directory, "a directory")
    case .fifo: expect(what.kind == .fifo, "a fifo")
    case .characterDevice:
        let device = UInt64(entry.major & 0xff) << 8 | UInt64(entry.minor)
        expect(what.kind == .characterDevice && what.device == device, "a device", Int(what.device))
    case .symbolicLink:
        var text = InlineArray<1024, UInt8>(repeating: 0)
        var span = text.mutableSpan
        var count = -1
        found.object.withShared(&context) { locked, context in
            var bytes = span.mutableBytes
            do throws(Refusal) { count = try locked.readLink(&bytes, &context) } catch { failed("no link text") }
        }
        expect(count >= 0 && same(text.span.bytes.extracting(0..<max(count, 0)), entry.linkText), "a link's text", count)
    case .hardLink, .blockDevice: break
    }
}

/// How many names the tree has below `directory`, at most `depth` deep.
@inline(never)
private func countNames(_ directory: borrowing Use<Vnode>, depth: Int, _ context: inout Sleepable) -> Int {
    var total = 0
    var below = InlineArray<16, UInt64>(repeating: 0)
    var directories = 0
    var index = 0
    let listed = list(directory, &context) { _, id, kind in
        if index >= 2 {
            total += 1
            if kind == .directory && directories < below.count {
                below[directories] = id
                directories += 1
            }
        }
        index += 1
    }
    expect(listed >= 2, "a directory without its dots", listed)
    if depth == 0 { return total }
    let mount = directory.object.mount.share()
    for at in 0..<directories {
        do throws(Refusal) {
            let child = try mount.object.vnode(below[at], .none, &context)
            total += countNames(child, depth: depth - 1, &context)
            child.end(&context)
        } catch {
            failed("a directory by its number")
        }
    }
    return total
}

/// Each entry of the archive against what is in the tree, and nothing more in the tree.
@inline(never) private func compareRoot(
    _ archive: RawSpan, _ caller: borrowing FileCaller, _ top: borrowing Use<Vnode>, isTest: Bool,
    _ context: inout Sleepable
) {
    var reader = ArchiveReader(archive)
    var number = 0, names = 0
    var buffer = InlineArray<1024, UInt8>(repeating: 0)
    do throws(ArchiveError) {
        while let entry = try reader.next() {
            let count = entryPath(entry, &buffer)
            if count > 0 && !isReplaced(archive, buffer.span.bytes.extracting(0..<count), after: number) {
                compare(entry, buffer.span.bytes.extracting(0..<count), caller, &context)
                names += 1
            }
            number += 1
        }
    } catch {
        failed("the archive cannot be read")
    }
    // The test archive leaves one directory out. Another's tree may be too large to count.
    if isTest {
        let parents = countNames(top, depth: 6, &context) - names
        expect(parents == 1, "names that the archive does not have", parents)
    }
}

/// What `./kb`'s test archive holds (tools/Sources/KBCore/TestArchive.swift), said here once
/// more, so that a reader and an unpacking that agree on something wrong are found out.
@inline(never) private func checkTestArchive(_ caller: borrowing FileCaller, _ context: inout Sleepable) {
    func look(_ path: StaticString, _ kind: VnodeKind, _ mode: UInt16, _ owner: UInt32, _ size: UInt64,
              _ context: inout Sleepable) -> UInt64 {
        do throws(Failure) {
            let found = try open(caller, str(path), .noFollow, &context)
            let what = status(found, &context)
            expect(what.kind == kind && what.mode == mode && what.owner == owner, "the test archive's file", Int(what.mode))
            if kind != .directory { expect(what.size == size, "the test archive's size", Int(what.size)) }
            found.end(&context)
            return what.id
        } catch {
            failed("a file of the test archive", errnoOf(error))
            return 0
        }
    }
    _ = look("etc/motd", .file, 0o644, 0, 19, &context)
    _ = look("etc/empty", .file, 0o600, 0, 0, &context)
    _ = look("etc/dup", .file, 0o644, 0, 7, &context)
    let shell = look("bin/sh", .file, 0o555, 0, 10000, &context)
    expect(look("bin/[", .file, 0o555, 0, 10000, &context) == shell, "a hard link of its own")
    _ = look("bin/link", .link, 0o755, 0, 2, &context)
    _ = look("dev/null", .characterDevice, 0o666, 0, 0, &context)
    _ = look("var/run/fifo", .fifo, 0o600, 0, 0, &context)
    _ = look("tmp", .directory, 0o1777, 0, 0, &context)
    _ = look("home/user", .directory, 0o750, 1001, 0, &context)
    _ = look("home/user/su", .file, 0o4755, 1001, 3, &context)
    _ = look("implicit/child", .file, 0o644, 0, 6, &context)
    _ = look("implicit", .directory, 0o755, 0, 0, &context)
    do throws(Failure) {
        let file = try open(caller, str("bin/sh"), .none, &context)
        var buffer = InlineArray<512, UInt8>(repeating: 0)
        expect(get(file, at: 9728, into: &buffer, count: 512, &context) == 272, "the end of a file")
        for index in 0..<272 { expect(buffer[index] == UInt8((9728 + index) % 251), "a byte of bin/sh", index) }
        file.end(&context)
        // A name longer than `ustar` holds, which came in an extended header.
        var long = Text("long/")
        long.add(0x6e, times: 200)
        try open(caller, long.span, .none, &context).end(&context)
    } catch {
        failed("the test archive's contents", errnoOf(error))
    }
}

@inline(never) private func testRoot(
    _ root: borrowing Ref<Mount>?, _ loader: borrowing LoaderMetadata, _ handoff: Handoff,
    _ files: borrowing Use<DescriptorTable>, _ context: inout Sleepable
) {
    let file = loader.preloaded("root_archive", handoff)
    switch root {
    case .none:
        // `./kb` says when it has preloaded its archive.
        report("the root from the archive", !loader.isSet("debug.kane.root_test", to: "1"))
    case .some(let mount):
        let before = failureCount()
        do throws(Errno) {
            let top = try tmpFsRoot(mount.object, &context)
            let caller = try rootCaller(top, files)
            let isTest = loader.isSet("debug.kane.root_test", to: "1")
            compareRoot(file.bytes, caller, top, isTest: isTest, &context)
            if isTest { checkTestArchive(caller, &context) }
            top.end(&context)
        } catch {
            failed("the root's directory", code(error))
        }
        finishDropped(&context)
        report("the root from the archive", failureCount() == before)
    }
}

// MARK: Random calls against a model

private var modelNodes: Int { 64 }
private var modelEntries: Int { 128 }
private var fileBytes: Int { 12288 }
private var modelFiles: Int { 16 }

/// The names that directories and files get, and those that links get. No link's name is on
/// the way of a path, so that the model need not follow one.
private var names: Int { 4 }
private var linkNames: Int { 2 }

private func addName(_ name: Int, to text: inout Text) {
    switch name {
    case 0: text.add("a")
    case 1: text.add("b")
    case 2: text.add("c")
    // The longest that there may be.
    case 3: text.add(0x78, times: 255)
    case 4: text.add("l")
    default: text.add("m")
    }
}

private enum Kind: UInt8 { case free, directory, file, link }

private struct ModelNode: BitwiseCopyable {
    var kind = Kind.free
    var links = 0
    /// Of a directory: where it is.
    var parent = 0
    var name = 0
    /// Of a file.
    var size = 0
    /// A bit for each page that has one.
    var pages: UInt8 = 0
    /// Which contents are its own. Of a link: which text it has.
    var content = 0
}

private struct ModelEntry: BitwiseCopyable {
    /// The directory's node plus 1; 0 is a free entry.
    var directory = 0
    var name = 0
    var node = 0
}

private struct Model: ~Copyable {
    var nodes: Table<ModelNode>
    var entries: Table<ModelEntry>
    var data: Table<UInt8>
    var isContentUsed = InlineArray<16, Bool>(repeating: false)

    init() throws(Errno) {
        var nodes = try Table<ModelNode>(capacity: modelNodes)
        for _ in 0..<modelNodes { try nodes.append(ModelNode()) }
        var entries = try Table<ModelEntry>(capacity: modelEntries)
        for _ in 0..<modelEntries { try entries.append(ModelEntry()) }
        var data = try Table<UInt8>(capacity: modelFiles * fileBytes)
        for _ in 0..<modelFiles * fileBytes { try data.append(0) }
        nodes[0] = ModelNode(kind: .directory, links: 2)
        self.nodes = nodes
        self.entries = entries
        self.data = data
    }

    borrowing func entry(_ directory: Int, _ name: Int) -> Int? {
        for index in 0..<modelEntries where entries[index].directory == directory + 1 && entries[index].name == name {
            return index
        }
        return nil
    }
    borrowing func child(_ directory: Int, _ name: Int) -> Int? {
        guard let index = entry(directory, name) else { return nil }
        return entries[index].node
    }
    borrowing func isEmpty(_ directory: Int) -> Bool {
        for index in 0..<modelEntries where entries[index].directory == directory + 1 { return false }
        return true
    }
    /// Whether `directory` is `above`, or below it.
    borrowing func isWithin(_ directory: Int, _ above: Int) -> Bool {
        var at = directory
        while at != 0 {
            if at == above { return true }
            at = nodes[at].parent
        }
        return above == 0
    }
    borrowing func depth(_ directory: Int) -> Int {
        var at = directory, depth = 0
        while at != 0 {
            at = nodes[at].parent
            depth += 1
        }
        return depth
    }

    /// The path of a directory, from the top. At most one long name fits, so the model keeps
    /// long-named directories at the top.
    borrowing func path(_ directory: Int, _ text: inout Text) {
        var chain = InlineArray<8, Int>(repeating: 0)
        var at = directory, count = 0
        while at != 0 {
            chain[count] = nodes[at].name
            at = nodes[at].parent
            count += 1
        }
        while count > 0 {
            count -= 1
            addName(chain[count], to: &text)
            text.add("/")
        }
    }

    borrowing func freeNode() -> Int? {
        for index in 1..<modelNodes where nodes[index].kind == .free { return index }
        return nil
    }
    borrowing func freeEntry() -> Int? {
        for index in 0..<modelEntries where entries[index].directory == 0 { return index }
        return nil
    }

    mutating func add(_ directory: Int, _ name: Int, _ node: Int) {
        guard let at = freeEntry() else { return }
        entries[at] = ModelEntry(directory: directory + 1, name: name, node: node)
    }

    /// A name goes, and the file with its last one.
    mutating func remove(_ directory: Int, _ name: Int) {
        guard let at = entry(directory, name) else { return }
        let node = entries[at].node
        entries[at] = ModelEntry()
        if nodes[node].kind == .directory {
            nodes[directory].links -= 1
            nodes[node] = ModelNode()
        } else {
            nodes[node].links -= 1
            if nodes[node].links == 0 {
                if nodes[node].kind == .file { isContentUsed[nodes[node].content] = false }
                nodes[node] = ModelNode()
            }
        }
    }

    var liveNodes: Int {
        var count = 0
        for index in 0..<modelNodes where nodes[index].kind != .free { count += 1 }
        return count
    }
}

/// A name in a directory, perhaps through a name that may or may not be a directory.
private struct Spot: BitwiseCopyable {
    var directory = 0
    var through: Int? = nil
    var name = 0
}

private func anyDirectory(_ model: borrowing Model, _ random: inout Random) -> Int {
    var count = 0
    for index in 0..<modelNodes where model.nodes[index].kind == .directory { count += 1 }
    var wanted = random.below(count)
    for index in 0..<modelNodes where model.nodes[index].kind == .directory {
        if wanted == 0 { return index }
        wanted -= 1
    }
    return 0
}

private func anySpot(_ model: borrowing Model, _ random: inout Random, link: Bool) -> Spot {
    var spot = Spot(directory: anyDirectory(model, &random))
    if random.below(10) == 0 { spot.through = random.below(names - 1) }
    spot.name = link ? names + random.below(linkNames) : random.below(names)
    return spot
}

private func text(_ model: borrowing Model, _ spot: Spot) -> Text {
    var text = Text()
    model.path(spot.directory, &text)
    if let through = spot.through {
        addName(through, to: &text)
        text.add("/")
    }
    addName(spot.name, to: &text)
    return text
}

/// The directory that the spot's name is looked for in, or minus the error.
private func parent(_ model: borrowing Model, _ spot: Spot) -> Int {
    guard let through = spot.through else { return spot.directory }
    guard let node = model.child(spot.directory, through) else { return -code(.ENOENT) }
    return model.nodes[node].kind == .directory ? node : -code(.ENOTDIR)
}

/// A directory may be made or moved to here: not too deep, and long names only at the top, so
/// that a path stays within `Text`.
private func mayHoldDirectory(_ model: borrowing Model, _ directory: Int, _ name: Int) -> Bool {
    model.depth(directory) < 4 && (name != 3 || directory == 0)
}

@inline(never) private func modelCreate(
    _ model: inout Model, _ kind: Kind, _ spot: Spot, _ caller: borrowing FileCaller, _ random: inout Random,
    _ context: inout Sleepable
) {
    let above = parent(model, spot)
    let path = text(model, spot)
    var content = 0
    var expected = 0
    if above < 0 {
        expected = -above
    } else if model.entry(above, spot.name) != nil {
        expected = code(.EEXIST)
    } else {
        // What the model has no room for is not tried.
        if model.freeNode() == nil || model.freeEntry() == nil { return }
        if kind == .directory && !mayHoldDirectory(model, above, spot.name) { return }
        if kind == .file {
            while content < modelFiles && model.isContentUsed[content] { content += 1 }
            if content == modelFiles { return }
        }
        if kind == .link { content = random.below(3) }
    }
    let got: Int
    switch kind {
    case .directory: got = makeDirectory(caller, path.span, &context)
    case .file: got = makeFile(caller, path.span, &context)
    default: got = makeSymbolic(caller, linkText(content).span, path.span, &context)
    }
    expect(got == expected, "a make", got * 1000 + expected)
    if expected != 0 || got != 0 { return }
    guard let node = model.freeNode() else { return }
    model.nodes[node] = ModelNode(kind: kind, links: kind == .directory ? 2 : 1, parent: above, name: spot.name,
                                  content: content)
    model.add(above, spot.name, node)
    if kind == .directory { model.nodes[above].links += 1 }
    if kind == .file {
        model.isContentUsed[content] = true
        for index in 0..<fileBytes { model.data[content * fileBytes + index] = 0 }
    }
}

private func linkText(_ which: Int) -> Text {
    switch which {
    case 0: return Text("a")
    case 1: return Text("../b/c")
    default: return Text("")
    }
}

/// The node that a spot names, or minus the error.
private func named(_ model: borrowing Model, _ spot: Spot) -> Int {
    let above = parent(model, spot)
    if above < 0 { return above }
    return model.child(above, spot.name) ?? -code(.ENOENT)
}

@inline(never) private func modelLink(
    _ model: inout Model, _ source: Spot, _ target: Spot, _ caller: borrowing FileCaller, _ context: inout Sleepable
) {
    let node = named(model, source)
    let above = parent(model, target)
    var expected = 0
    if node < 0 {
        expected = -node
    } else if model.nodes[node].kind == .directory {
        expected = code(.EPERM)
    } else if above < 0 {
        expected = -above
    } else if model.entry(above, target.name) != nil {
        expected = code(.EEXIST)
    } else if model.freeEntry() == nil {
        return
    } else if (model.nodes[node].kind == .link) != (target.name >= names) {
        // Each kind keeps its names.
        return
    }
    let got = makeLink(caller, text(model, source).span, text(model, target).span, &context)
    expect(got == expected, "a link", got * 1000 + expected)
    if expected != 0 || got != 0 { return }
    model.nodes[node].links += 1
    model.add(above, target.name, node)
}

@inline(never) private func modelRemove(
    _ model: inout Model, _ spot: Spot, isDirectory: Bool, _ caller: borrowing FileCaller, _ context: inout Sleepable
) {
    let node = named(model, spot)
    var expected = 0
    if node < 0 {
        expected = -node
    } else if isDirectory {
        if model.nodes[node].kind != .directory {
            expected = code(.ENOTDIR)
        } else if !model.isEmpty(node) {
            expected = code(.ENOTEMPTY)
        }
    } else if model.nodes[node].kind == .directory {
        expected = code(.EPERM)
    }
    let path = text(model, spot)
    let got = isDirectory ? removeEmpty(caller, path.span, &context) : remove(caller, path.span, &context)
    expect(got == expected, "a removal", got * 1000 + expected)
    if expected == 0 && got == 0 { model.remove(parent(model, spot), spot.name) }
}

/// What stock refuses a rename with, or 0.
private func renameError(_ model: borrowing Model, _ node: Int, _ above: Int, _ into: Int, _ target: Int?) -> Int {
    let isDirectory = model.nodes[node].kind == .directory
    // The layer looks first for a directory that would go into itself. Stock looks at the
    // kinds first, and so says `ENOTDIR` when such a one would go onto a file.
    if isDirectory && model.isWithin(into, node) { return code(.EINVAL) }
    if let target {
        let isOntoDirectory = model.nodes[target].kind == .directory
        if isDirectory && !isOntoDirectory { return code(.ENOTDIR) }
        if !isDirectory && isOntoDirectory { return code(.EISDIR) }
    }
    guard let target else { return 0 }
    let isOntoDirectory = model.nodes[target].kind == .directory
    if isOntoDirectory && model.isWithin(above, target) { return code(.ENOTEMPTY) }
    if target == node { return 0 }
    if isOntoDirectory && !model.isEmpty(target) { return code(.ENOTEMPTY) }
    return 0
}

@inline(never) private func modelRename(
    _ model: inout Model, _ source: Spot, _ destination: Spot, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) {
    let node = named(model, source)
    let above = parent(model, source), into = parent(model, destination)
    var expected = 0
    var target: Int? = nil
    if node < 0 {
        expected = -node
    } else if into < 0 {
        expected = -into
    } else {
        target = model.child(into, destination.name)
        expected = renameError(model, node, above, into, target)
        if expected == 0 {
            if (model.nodes[node].kind == .link) != (destination.name >= names) { return }
            if model.nodes[node].kind == .directory && !mayHoldDirectory(model, into, destination.name) { return }
            // Moving a directory moves what is in it deeper.
            if model.nodes[node].kind == .directory && !model.isEmpty(node) && into != above { return }
            if target == nil && model.freeEntry() == nil { return }
        }
    }
    let got = move(caller, text(model, source).span, text(model, destination).span, &context)
    expect(got == expected, "a rename", got * 1000 + expected)
    if expected != 0 || got != 0 || target == node { return }
    if target != nil { model.remove(into, destination.name) }
    if let at = model.entry(above, source.name) { model.entries[at] = ModelEntry() }
    model.add(into, destination.name, node)
    if model.nodes[node].kind == .directory {
        model.nodes[above].links -= 1
        model.nodes[into].links += 1
        model.nodes[node].parent = into
    }
    model.nodes[node].name = destination.name
}

private func pagesOf(_ bytes: Int) -> Int { (bytes + 4095) / 4096 }

/// A write, a truncation or a read of a file, if the spot names one.
@inline(never) private func modelData(
    _ model: inout Model, _ spot: Spot, _ caller: borrowing FileCaller, _ random: inout Random,
    _ context: inout Sleepable
) {
    let node = named(model, spot)
    if node < 0 || model.nodes[node].kind != .file {
        let got = result { () throws(Failure) in
            try open(caller, text(model, spot).span, .none, &context).end(&context)
        }
        expect(got == (node < 0 ? -node : 0), "a walk", got * 1000)
        return
    }
    let file: Use<Vnode>
    do throws(Failure) {
        file = try open(caller, text(model, spot).span, .none, &context)
    } catch {
        return failed("a file of the model is not there", errnoOf(error))
    }
    let content = model.nodes[node].content, base = content * fileBytes
    switch random.below(4) {
    case 0, 1:
        let offset = random.below(fileBytes - 700), count = 1 + random.below(700)
        let seed = UInt8(truncatingIfNeeded: random.next())
        expect(put(file, at: UInt64(offset), count: count, seed: seed, &context) == 0, "a write")
        for index in offset..<offset + count { model.data[base + index] = pattern(seed, index) }
        model.nodes[node].size = max(model.nodes[node].size, offset + count)
        for page in offset / 4096..<pagesOf(offset + count) { model.nodes[node].pages |= 1 << page }
    case 2:
        let size = random.below(3) == 0 ? random.below(4) * 4096 : random.below(fileBytes)
        expect(truncate(file, UInt64(size), &context) == 0, "a truncation")
        for index in min(size, model.nodes[node].size)..<fileBytes { model.data[base + index] = 0 }
        model.nodes[node].size = size
        model.nodes[node].pages &= UInt8((1 << pagesOf(size)) - 1)
    default:
        let offset = random.below(fileBytes), count = 1 + random.below(512)
        var buffer = InlineArray<512, UInt8>(repeating: 0xee)
        let expected = max(0, min(count, model.nodes[node].size - offset))
        let got = get(file, at: UInt64(offset), into: &buffer, count: count, &context)
        expect(got == expected, "how much is read", got * 100000 + expected)
        for index in 0..<min(got, expected) where buffer[index] != model.data[base + offset + index] {
            failed("a byte that was read", offset + index)
            break
        }
    }
    file.end(&context)
}

/// Every directory's names, and every file's status and contents.
@inline(never) private func compareModel(
    _ model: borrowing Model, _ caller: borrowing FileCaller, _ context: inout Sleepable
) {
    for index in 0..<modelNodes where model.nodes[index].kind == .directory {
        var path = Text()
        model.path(index, &path)
        path.add(".")
        do throws(Failure) {
            let directory = try open(caller, path.span, .none, &context)
            compareDirectory(model, index, directory, caller, &context)
            directory.end(&context)
        } catch {
            failed("a directory of the model is not there", errnoOf(error))
        }
    }
    for index in 0..<modelEntries where model.entries[index].directory != 0 {
        compareEntry(model, model.entries[index], caller, &context)
    }
}

@inline(never) private func compareDirectory(
    _ model: borrowing Model, _ node: Int, _ directory: borrowing Use<Vnode>, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) {
    var seen = InlineArray<8, Bool>(repeating: false)
    var at = 0
    var above = Text()
    model.path(model.nodes[node].parent, &above)
    above.add(".")
    var dots = InlineArray<2, UInt64>(repeating: 0)
    _ = list(directory, &context) { name, id, _ in
        if at < 2 { dots[at] = id }
        if at >= 2 {
            var which = -1
            for candidate in 0..<names + linkNames {
                var text = Text()
                addName(candidate, to: &text)
                if same(text.span, name) { which = candidate }
            }
            if which < 0 || seen[which] || model.entry(node, which) == nil {
                failed("a name that the model does not have", which)
            } else {
                seen[which] = true
            }
        }
        at += 1
    }
    var expected = 0
    for name in 0..<names + linkNames where model.entry(node, name) != nil { expected += 1 }
    expect(at == expected + 2, "how many names", at)
    let what = status(directory, &context)
    expect(Int(what.links) == model.nodes[node].links, "a directory's links", Int(what.links))
    expect(dots[0] == what.id, "what `.` is", Int(dots[0]))
    do throws(Failure) {
        let parent = try open(caller, above.span, .none, &context)
        expect(dots[1] == status(parent, &context).id, "what `..` is", Int(dots[1]))
        parent.end(&context)
    } catch {
        failed("a directory's parent is not there", errnoOf(error))
    }
}

@inline(never) private func compareEntry(
    _ model: borrowing Model, _ entry: ModelEntry, _ caller: borrowing FileCaller, _ context: inout Sleepable
) {
    let node = model.nodes[entry.node]
    var path = Text()
    model.path(entry.directory - 1, &path)
    addName(entry.name, to: &path)
    do throws(Failure) {
        let file = try open(caller, path.span, .noFollow, &context)
        let what = status(file, &context)
        switch node.kind {
        case .directory: expect(what.kind == .directory, "a directory's kind")
        case .link:
            expect(what.kind == .link && what.size == UInt64(linkText(node.content).count), "a link", Int(what.size))
            expect(Int(what.links) == node.links, "a link's links")
        case .file:
            expect(what.kind == .file && Int(what.size) == node.size, "a size", Int(what.size))
            expect(Int(what.links) == node.links, "a file's links", Int(what.links))
            expect(Int(what.blocks) == 8 * node.pages.nonzeroBitCount, "blocks", Int(what.blocks))
            compareBytes(model, entry.node, file, &context)
        case .free: failed("a name of nothing")
        }
        file.end(&context)
    } catch {
        failed("a name of the model is not there", errnoOf(error))
    }
}

@inline(never) private func compareBytes(
    _ model: borrowing Model, _ node: Int, _ file: borrowing Use<Vnode>, _ context: inout Sleepable
) {
    let size = model.nodes[node].size, base = model.nodes[node].content * fileBytes
    var buffer = InlineArray<512, UInt8>(repeating: 0)
    var offset = 0
    while offset < size {
        let count = min(512, size - offset)
        expect(get(file, at: UInt64(offset), into: &buffer, count: count, &context) == count, "a short read", offset)
        for index in 0..<count where buffer[index] != model.data[base + offset + index] {
            return failed("a byte of a file", offset + index)
        }
        offset += count
    }
}

@inline(never) private func modelStep(
    _ model: inout Model, _ caller: borrowing FileCaller, _ random: inout Random, _ context: inout Sleepable
) {
    let isLink = random.below(5) == 0
    let spot = anySpot(model, &random, link: isLink)
    switch random.below(16) {
    case 0, 1: modelCreate(&model, isLink ? .link : .directory, spot, caller, &random, &context)
    case 2, 3: modelCreate(&model, isLink ? .link : .file, spot, caller, &random, &context)
    case 4:
        let target = anySpot(model, &random, link: isLink)
        modelLink(&model, spot, target, caller, &context)
    case 5, 6: modelRemove(&model, spot, isDirectory: false, caller, &context)
    case 7: modelRemove(&model, spot, isDirectory: true, caller, &context)
    case 8, 9, 10:
        let target = anySpot(model, &random, link: isLink)
        modelRename(&model, spot, target, caller, &context)
    default:
        if !isLink { modelData(&model, spot, caller, &random, &context) }
    }
}

@inline(never) private func testModel(_ files: borrowing Use<DescriptorTable>, _ context: inout Sleepable) {
    let before = failureCount()
    for seed in 1..<4 as Range<UInt64> {
        do throws(Errno) {
            let fixture = try newFixture(files, Options(), 100 + seed, &context)
            var model = try Model()
            var random = Random(state: seed)
            var step = 0
            while step < 3000 && failureCount() == before {
                modelStep(&model, fixture.caller, &random, &context)
                if step % 250 == 249 { compareModel(model, fixture.caller, &context) }
                step += 1
            }
            compareModel(model, fixture.caller, &context)
            let numbers = try tmpFsStatistics(fixture.mount.object, &context)
            expect(Int(numbers.nodes) - Int(numbers.freeNodes) == model.liveNodes, "how many files there are",
                   Int(numbers.freeNodes))
            if failureCount() != before { log("    tmpfs: seed \(seed), step \(step)") }
            end(fixture, &context)
        } catch {
            failed("no mount for the model", code(error))
        }
    }
    report("tmpfs against a model of names", failureCount() == before)
}

// MARK: Data

@inline(never)
private func isZeros(_ file: borrowing Use<Vnode>, at offset: UInt64, count: Int, _ context: inout Sleepable) -> Bool {
    var buffer = InlineArray<512, UInt8>(repeating: 0xee)
    if get(file, at: offset, into: &buffer, count: count, &context) != count { return false }
    for index in 0..<count where buffer[index] != 0 { return false }
    return true
}

@inline(never) private func isPattern(
    _ file: borrowing Use<Vnode>, at offset: UInt64, count: Int, seed: UInt8, _ context: inout Sleepable
) -> Bool {
    var buffer = InlineArray<512, UInt8>(repeating: 0)
    if get(file, at: offset, into: &buffer, count: count, &context) != count { return false }
    for index in 0..<count where buffer[index] != pattern(seed, Int(offset) + index) { return false }
    return true
}

@inline(never) private func holesAndTruncation(_ file: borrowing Use<Vnode>, _ context: inout Sleepable) {
    expect(put(file, at: 10000, count: 100, seed: 1, &context) == 0, "a write behind a hole")
    var what = status(file, &context)
    expect(what.size == 10100 && what.blocks == 8, "a hole costs nothing", Int(what.blocks))
    expect(isZeros(file, at: 0, count: 512, &context) && isZeros(file, at: 9800, count: 200, &context), "a hole's zeros")
    expect(isPattern(file, at: 10000, count: 100, seed: 1, &context), "behind the hole")
    var buffer = InlineArray<512, UInt8>(repeating: 0)
    expect(get(file, at: 10100, into: &buffer, count: 512, &context) == 0, "a read at the end")
    expect(get(file, at: 1 << 62, into: &buffer, count: 512, &context) == 0, "a read far behind the end")
    expect(truncate(file, 5000, &context) == 0 && status(file, &context).blocks == 0, "a page that is cut off goes")
    expect(put(file, at: 0, count: 16384, seed: 2, &context) == 0, "four pages")
    expect(status(file, &context).blocks == 32, "four pages' blocks")
    expect(isPattern(file, at: 4000, count: 512, seed: 2, &context), "across two pages")
    expect(truncate(file, 100, &context) == 0 && truncate(file, 16384, &context) == 0, "shorter and longer")
    expect(isPattern(file, at: 0, count: 100, seed: 2, &context), "what stayed")
    expect(isZeros(file, at: 100, count: 512, &context) && isZeros(file, at: 3896, count: 200, &context),
           "old bytes do not come back")
    what = status(file, &context)
    expect(what.size == 16384 && what.blocks == 8, "one page is left", Int(what.blocks))
    // Far out, where only one page is.
    expect(put(file, at: (1 << 40) - 10, count: 10, seed: 3, &context) == 0, "a write at a terabyte")
    expect(status(file, &context).size == 1 << 40 && status(file, &context).blocks == 16, "a sparse file")
    expect(isPattern(file, at: (1 << 40) - 10, count: 10, seed: 3, &context), "at a terabyte")
    expect(truncate(file, 0, &context) == 0 && status(file, &context).blocks == 0, "cut to nothing")
}

@inline(never) private func setTo(
    _ file: borrowing Use<Vnode>, _ caller: borrowing FileCaller, _ change: StatusChange, _ context: inout Sleepable
) -> Int {
    changing(file, &context) { (locked, context) throws(Refusal) in
        let attributes = try locked.attributes()
        let token: Authorized<Security.Access<VnodeAttributes>>
        do throws(Errno) {
            token = try authorize(.access(.administer), caller.credential.object, on: attributes)
        } catch {
            throw .errno(error)
        }
        try locked.setStatus(change, token, &context)
    }
}

private func flags(_ value: UInt32) -> StatusChange {
    var change = StatusChange()
    change.flags = value
    return change
}

private func later(_ one: Timestamp, _ other: Timestamp) -> Bool {
    one.seconds > other.seconds || (one.seconds == other.seconds && one.nanoseconds > other.nanoseconds)
}

@inline(never) private func pause(_ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
}

@inline(never) private func timesAndFlags(
    _ caller: borrowing FileCaller, _ top: borrowing Use<Vnode>, _ file: borrowing Use<Vnode>,
    _ context: inout Sleepable
) {
    let first = status(file, &context), directory = status(top, &context)
    pause(&context)
    expect(put(file, at: 0, count: 10, seed: 4, &context) == 0, "a write")
    let written = status(file, &context)
    expect(later(written.modified, first.modified) && later(written.changed, first.changed)
           && written.born == first.born, "the times of a write")
    pause(&context)
    var buffer = InlineArray<512, UInt8>(repeating: 0)
    _ = get(file, at: 0, into: &buffer, count: 10, &context)
    expect(later(status(file, &context).accessed, written.accessed), "the time of a read")
    pause(&context)
    var mode = StatusChange()
    mode.mode = 0o4711
    expect(setTo(file, caller, mode, &context) == 0, "chmod")
    let changed = status(file, &context)
    expect(changed.mode == 0o4711 && later(changed.changed, written.changed)
           && changed.modified == written.modified, "the times of chmod")
    pause(&context)
    expect(makeFile(caller, str("other"), &context) == 0, "a second file")
    expect(later(status(top, &context).modified, directory.modified), "the directory's time")

    // Stock's flags.
    expect(setTo(file, caller, flags(0x20), &context) == code(.EOPNOTSUPP), "a flag that is not taken")
    expect(setTo(file, caller, flags(0x2), &context) == 0 && status(file, &context).flags == 2, "immutable")
    expect(put(file, at: 0, count: 1, seed: 1, &context) == code(.EPERM), "a write of an immutable file")
    expect(truncate(file, 0, &context) == code(.EPERM), "truncating it")
    expect(setTo(file, caller, mode, &context) == code(.EPERM), "chmod of it")
    expect(remove(caller, str("f"), &context) == code(.EPERM), "removing it")
    expect(move(caller, str("f"), str("g"), &context) == code(.EPERM), "renaming it")
    expect(move(caller, str("other"), str("f"), &context) == code(.EPERM), "renaming onto it")
    expect(makeLink(caller, str("f"), str("g"), &context) == code(.EPERM), "a link to it")
    // Append only.
    expect(setTo(file, caller, flags(0x4), &context) == 0, "append only")
    expect(put(file, at: 0, count: 1, seed: 1, &context) == code(.EPERM), "a write before the end")
    expect(put(file, at: status(file, &context).size, count: 1, seed: 1, &context) == 0, "a write at the end")
    expect(remove(caller, str("f"), &context) == code(.EPERM), "removing an append-only file")
    // May not be removed, but written.
    expect(setTo(file, caller, flags(0x10), &context) == 0, "no unlink")
    expect(remove(caller, str("f"), &context) == code(.EPERM), "removing what may not be")
    expect(put(file, at: 0, count: 1, seed: 1, &context) == 0, "writing what may not be removed")
    expect(setTo(file, caller, flags(0), &context) == 0, "no flags")
    // An immutable directory keeps its names.
    expect(setTo(top, caller, flags(0x2_0000), &context) == 0, "an immutable directory")
    expect(makeFile(caller, str("new"), &context) == code(.EPERM), "a file in it")
    expect(remove(caller, str("f"), &context) == code(.EPERM), "a removal from it")
    expect(move(caller, str("f"), str("g"), &context) == code(.EPERM), "a rename in it")
    expect(setTo(top, caller, flags(0), &context) == 0, "a directory with no flags")
}

@inline(never) private func testData(_ files: borrowing Use<DescriptorTable>, _ context: inout Sleepable) {
    let before = failureCount()
    do throws(Errno) {
        let fixture = try newFixture(files, Options(), 110, &context)
        expect(makeFile(fixture.caller, str("f"), &context) == 0, "a file")
        do throws(Failure) {
            let file = try open(fixture.caller, str("f"), .none, &context)
            holesAndTruncation(file, &context)
            timesAndFlags(fixture.caller, fixture.top, file, &context)
            file.end(&context)
        } catch {
            failed("the file is not there", errnoOf(error))
        }
        end(fixture, &context)
    } catch {
        failed("no mount", code(error))
    }
    report("tmpfs data, times and flags", failureCount() == before)
}

// MARK: Limits

private func numbered(_ number: Int) -> Text {
    var text = Text("n")
    text.add(UInt8(truncatingIfNeeded: 0x30 + number / 10))
    text.add(UInt8(truncatingIfNeeded: 0x30 + number % 10))
    return text
}

@inline(never) private func nodeLimit(_ caller: borrowing FileCaller, _ context: inout Sleepable) {
    // The root is the first of the ten.
    for number in 0..<9 { expect(makeFile(caller, numbered(number).span, &context) == 0, "a file", number) }
    expect(makeFile(caller, str("x"), &context) == code(.ENOSPC), "a file too many")
    expect(makeDirectory(caller, str("x"), &context) == code(.ENOSPC), "a directory too many")
    expect(makeSymbolic(caller, str("y"), str("x"), &context) == code(.ENOSPC), "a link too many")
    // A second name is no file.
    expect(makeLink(caller, str("n00"), str("x"), &context) == 0, "a second name")
    expect(remove(caller, str("n00"), &context) == 0, "one name of two")
    expect(makeFile(caller, str("y"), &context) == code(.ENOSPC), "the file is still there")
    expect(remove(caller, str("x"), &context) == 0, "its last name")
    finishDropped(&context)
    expect(makeFile(caller, str("y"), &context) == 0, "a number is free again")
    expect(remove(caller, str("y"), &context) == 0, "and goes")
    for number in 1..<9 { expect(remove(caller, numbered(number).span, &context) == 0, "a removal", number) }
}

@inline(never) private func sizeLimit(_ caller: borrowing FileCaller, _ context: inout Sleepable) {
    expect(makeFile(caller, str("f"), &context) == 0, "a file")
    do throws(Failure) {
        let file = try open(caller, str("f"), .none, &context)
        expect(put(file, at: 0, count: 100, seed: 1, &context) == 0, "a small write")
        // Stock's: a write that cannot be whole leaves the file as long as it was.
        var buffer = InlineArray<512, UInt8>(repeating: 0)
        expect(put(file, at: 100, count: 100_000, seed: 2, &context) == code(.ENOSPC), "a write beyond the size")
        let what = status(file, &context)
        // The pieces that were written whole stay: the test writes 512 bytes a call.
        expect(what.size <= 16 * 4096 && what.blocks <= 16 * 8, "no more than the size", Int(what.size))
        expect(get(file, at: what.size, into: &buffer, count: 512, &context) == 0, "nothing behind the end")
        expect(truncate(file, 0, &context) == 0 && status(file, &context).blocks == 0, "its pages go")
        // All 16 pages of data, and then no file more.
        for page in 0..<16 { expect(put(file, at: UInt64(page) * 4096, count: 1, seed: 1, &context) == 0, "a page", page) }
        expect(put(file, at: 16 * 4096, count: 1, seed: 1, &context) == code(.ENOSPC), "a page too many")
        expect(status(file, &context).size == 15 * 4096 + 1, "and the file is as long as before")
        expect(makeFile(caller, str("g"), &context) == code(.ENOSPC), "no room for a file")
        // A hole needs none.
        expect(truncate(file, 99_999, &context) == 0, "a longer file with holes")
        expect(truncate(file, 62_000, &context) == 0, "a shorter one")
        // `maxfilesize`: the part that fits is written, and the rest is `EFBIG`.
        expect(truncate(file, 0, &context) == 0, "empty")
        expect(put(file, at: 99_990, count: 20, seed: 1, &context) == code(.EFBIG), "over the largest size")
        expect(status(file, &context).size == 100_000, "the part that fits", Int(status(file, &context).size))
        expect(put(file, at: 100_000, count: 1, seed: 1, &context) == code(.EFBIG), "at the largest size")
        expect(truncate(file, 100_001, &context) == code(.EFBIG), "a truncation beyond it")
        expect(truncate(file, 100_000, &context) == 0, "up to it")
        file.end(&context)
    } catch {
        failed("the file is not there", errnoOf(error))
    }
}

@inline(never) private func checkStatistics(_ top: borrowing Use<Vnode>, _ context: inout Sleepable) {
    do throws(Errno) {
        let numbers = try tmpFsStatistics(top.object.mount.object, &context)
        expect(numbers.blockSize == 4096 && numbers.blocks == 16, "blocks", Int(numbers.blocks))
        expect(numbers.free == 15 && numbers.available == 15, "free blocks", Int(numbers.free))
        expect(numbers.nodes == 10 && numbers.freeNodes == 9, "files", Int(numbers.freeNodes))
    } catch {
        failed("no statistics")
    }
}

@inline(never)
private func pathLimits(_ top: borrowing Use<Vnode>, _ caller: borrowing FileCaller, _ context: inout Sleepable) {
    top.object.withShared(&context) { locked, _ in
        do throws(Refusal) {
            let longest = try locked.limit(.nameLength), links = try locked.limit(.links)
            let text = try locked.limit(.symbolicLinkLength), bits = try locked.limit(.fileSizeBits)
            let hole = try locked.limit(.minimumHole)
            expect(longest == 255 && links == Int64(Int32.max) && text == 1024 && bits == 64 && hole == 4096,
                   "pathconf")
        } catch {
            failed("no pathconf")
        }
    }
    var long = Text()
    long.add(0x61, times: 256)
    expect(makeFile(caller, long.span, &context) == code(.ENAMETOOLONG), "a name of 256 bytes")
}

@inline(never) private func testLimits(_ files: borrowing Use<DescriptorTable>, _ context: inout Sleepable) {
    let before = failureCount()
    do throws(Errno) {
        var options = Options()
        options.size = 16 * 4096 - 100
        options.nodes = 10
        options.maxFileSize = 100_000
        options.mode = 0o700
        options.user = 7
        let fixture = try newFixture(files, options, 111, &context)
        let root = status(fixture.top, &context)
        expect(root.mode == 0o700 && root.owner == 7 && root.id == 2 && root.links == 2, "the root", Int(root.mode))
        checkStatistics(fixture.top, &context)
        pathLimits(fixture.top, fixture.caller, &context)
        nodeLimit(fixture.caller, &context)
        sizeLimit(fixture.caller, &context)
        end(fixture, &context)
    } catch {
        failed("no mount", code(error))
    }
    report("tmpfs limits and their errors", failureCount() == before)
}

// MARK: Unmounting

/// A forced unmount with a file in use, which was also removed.
@inline(never) private func forced(_ files: borrowing Use<DescriptorTable>, _ context: inout Sleepable) throws(Errno) {
    let fixture = try newFixture(files, Options(), 112, &context)
    expect(makeDirectory(fixture.caller, str("d"), &context) == 0, "a directory")
    expect(makeFile(fixture.caller, str("d/f"), &context) == 0, "a file")
    let mount = fixture.mount.share()
    do throws(Failure) {
        let file = try open(fixture.caller, str("d/f"), .none, &context)
        expect(put(file, at: 0, count: 5000, seed: 1, &context) == 0, "a write")
        expect(remove(fixture.caller, str("d/f"), &context) == 0, "removed while open")
        expect(isPattern(file, at: 0, count: 512, seed: 1, &context), "read while removed")
        expect(status(file, &context).links == 0, "no name")
        do throws(Errno) {
            try removeMount(mount, isForced: false, &context)
            failed("an unmount of what is in use")
        } catch {
            expect(error == .EBUSY, "the error of an unmount", code(error))
        }
        end(fixture, &context)
        // The vnode is dead.
        expect(truncate(file, 0, &context) != 0, "a change of a dead file")
        file.end(&context)
    } catch {
        failed("the file is not there", errnoOf(error))
    }
}

// MARK: Threads

private var workers: Int { 8 }

private struct Load: Counted, ~Copyable {
    let references = RefCount()
    let top: Use<Vnode>
    let files: Use<DescriptorTable>
    let seeds = Atomic<UInt64>(1)
    let isOver = Atomic<Bool>(false)
    init(_ top: consuming Use<Vnode>, _ files: consuming Use<DescriptorTable>) {
        self.top = top
        self.files = files
    }
}

/// One to three of a few names.
private func loadPath(_ random: inout Random) -> ShortText {
    var text = ShortText()
    let depth = 1 + random.below(3)
    for index in 0..<depth {
        if index > 0 { text.add("/") }
        text.add(UInt8(truncatingIfNeeded: 0x61 + random.below(3)))
    }
    return text
}

private func isAllowed(_ error: Int) -> Bool {
    switch error {
    // `EXDEV`: the mount was taken away between the two walks of a rename.
    case 0, code(.EXDEV), code(.ENOENT), code(.EEXIST), code(.ENOTDIR), code(.ENOTEMPTY), code(.EISDIR), code(.EINVAL),
         code(.EPERM), code(.EBUSY), code(.ENOMEM), code(.ENOSPC), code(.EBADF), code(.ENXIO), code(.EOPNOTSUPP):
        return true
    default: return false
    }
}

@inline(never) private func loadData(
    _ caller: borrowing FileCaller, _ path: RawSpan, _ random: inout Random, _ context: inout Sleepable
) -> Int {
    let file: Use<Vnode>
    do throws(Failure) { file = try open(caller, path, .none, &context) } catch { return errnoOf(error) }
    var error = 0
    if file.object.kind == .file {
        switch random.below(3) {
        case 0: error = put(file, at: UInt64(random.below(20000)), count: 1 + random.below(600), seed: 5, &context)
        case 1: error = truncate(file, UInt64(random.below(16000)), &context)
        default:
            var buffer = InlineArray<512, UInt8>(repeating: 0)
            let offset = random.below(20000)
            var span = buffer.mutableSpan
            var all = span.mutableBytes
            var mover = DataMover(&all)
            var count = 0
            file.object.withShared(&context) { locked, context in
                do throws(Refusal) {
                    try locked.read(at: UInt64(offset), &mover, &context)
                } catch {
                    count = -1
                }
            }
            if count == 0 { count = mover.moved }
            // A byte is one of the pattern's, or of a hole.
            for index in 0..<max(count, 0) where buffer[index] != 0 && buffer[index] != pattern(5, offset + index) {
                failed("a byte of another write", offset + index)
                break
            }
        }
    }
    file.end(&context)
    return error
}

@inline(never)
private func loadStep(_ caller: borrowing FileCaller, _ random: inout Random, _ context: inout Sleepable) -> Int {
    let path = loadPath(&random), other = loadPath(&random)
    switch random.below(14) {
    case 0, 1: return makeDirectory(caller, path.span, &context)
    case 2: return makeFile(caller, path.span, &context)
    case 3: return makeLink(caller, path.span, other.span, &context)
    case 4: return remove(caller, path.span, &context)
    case 5: return removeEmpty(caller, path.span, &context)
    case 6, 7, 8: return move(caller, path.span, other.span, &context)
    default: return loadData(caller, path.span, &random, &context)
    }
}

private enum Worker: ThreadBody {
    static func run(_ load: consuming Ref<Load>, _ context: inout Sleepable) {
        var random = Random(state: load.object.seeds.wrappingAdd(0x2545_f491_4f6c_dd1d, ordering: .relaxed).oldValue)
        let caller: FileCaller
        do throws(Errno) { caller = try rootCaller(load.object.top, load.object.files) } catch { return }
        while !load.object.isOver.load(ordering: .relaxed) {
            let error = loadStep(caller, &random, &context)
            if error == 0 {
                counts.done.wrappingAdd(1, ordering: .relaxed)
            } else {
                counts.refused.wrappingAdd(1, ordering: .relaxed)
                if !isAllowed(error) { failed("an error under load", error) }
            }
        }
    }
}

@inline(never) private func spawnAll(
    _ load: borrowing Ref<Load>, _ count: Int, _ context: inout Sleepable, _ then: (inout Sleepable) -> Void
) throws(Errno) {
    if count == 0 { return then(&context) }
    let thread = try spawn(Worker.self, load.share(), ThreadName("tmpfs", count), priority: 120, &context)
    do throws(Errno) {
        try spawnAll(load, count - 1, &context, then)
    } catch {
        load.object.isOver.store(true, ordering: .relaxed)
        thread.join(&context)
        throw error
    }
    thread.join(&context)
}

@inline(never) private func sleepFor(_ milliseconds: UInt64, _ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000 * milliseconds, &context)
}

/// Threads change the same few directories; memory runs out for a while; and in the end the
/// mount is taken away under them.
@inline(never) private func load(
    _ files: borrowing Use<DescriptorTable>, _ number: UInt64, failing: Bool, _ deepest: inout Int, _ refused: inout UInt64,
    _ context: inout Sleepable
) throws(Errno) {
    var options = Options()
    // Small enough to be full at times.
    options.size = 64 * 4096
    options.measuresStack = true
    let fixture = try newFixture(files, options, number, &context)
    let mount = fixture.mount.share()
    guard let load = Ref(Load(fixture.top.share(), files.share())) else { throw .ENOMEM }
    try spawnAll(load, workers, &context) { context in
        sleepFor(400, &context)
        if failing {
            failAllocations(11, every: true)
            sleepFor(300, &context)
            // Before it is stopped, which starts the count again.
            refused = refusedAllocations()
            failAllocations(0)
            sleepFor(100, &context)
        }
        deepest = max(deepest, tmpFsDeepestRename(mount.object))
        // Under them: what they have in use dies.
        do throws(Errno) { try removeMount(mount, isForced: true, &context) } catch { failed("no unmount", code(error)) }
        sleepFor(50, &context)
        load.object.isOver.store(true, ordering: .relaxed)
    }
    _ = consume load
    _ = consume fixture
    finishDropped(&context)
}

// MARK: All of it

/// Frames that callers have, and items of the zones, less what stacks and page tables hold.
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
        sleepFor(10, &context)
    }
    log("    before: \(before.frames) frames, \(before.items) items; after: \(now.frames) and \(now.items)")
    return false
}

/// Half a stack, for all from a thread's start down to a filesystem's `rename`.
private var deepestRename: Int { 8 << 10 }

@inline(never) private func testLoad(_ files: borrowing Use<DescriptorTable>, _ context: inout Sleepable) {
    let before = failureCount()
    var deepest = 0
    var refused: UInt64 = 0
    do throws(Errno) {
        // What the first mount and the first threads take for good is not counted.
        try load(files, 120, failing: false, &deepest, &refused, &context)
        sleepFor(100, &context)
        finishDropped(&context)
        let held = outstanding()
        try load(files, 121, failing: false, &deepest, &refused, &context)
        expect(isAllBack(held, &context), "something is left after the load")
        try load(files, 122, failing: true, &deepest, &refused, &context)
        expect(refused > 0, "no allocation failed")
        expect(isAllBack(held, &context), "something is left after failing allocations")
        try forced(files, &context)
        expect(isAllBack(held, &context), "something is left after a forced unmount")
    } catch {
        failAllocations(0)
        failed("the load", code(error))
    }
    log("    \(counts.done.load(ordering: .relaxed)) calls done, \(counts.refused.load(ordering: .relaxed)) refused")
    log("    a rename of tmpfs had \(deepest) bytes of the stack in use")
    expect(deepest > 0 && deepest <= deepestRename, "a rename is too deep", deepest)
    report("tmpfs under load, and nothing left", failureCount() == before)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testTmpFs(
    _ root: borrowing Ref<Mount>?, _ loader: borrowing LoaderMetadata, _ handoff: Handoff, _ context: inout Sleepable
) {
    do throws(Errno) {
        let files = try newDescriptorTable()
        testRoot(root, loader, handoff, files, &context)
        testModel(files, &context)
        testData(files, &context)
        testLimits(files, &context)
        testLoad(files, &context)
    } catch {
        report("tmpfs", false)
    }
}
