// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core
import KernelFoundation
import Security
import Synchronization
import Vfs

// The walk, the changes and `rename` (docs/lld/vnode-layer.md, Tests), on the filesystem of
// TreeFs.swift: one case for each rule of a path and each error, and then threads on all CPUs
// that change and walk the same few names while the filesystem says to try again, allocations
// fail and a mount comes and goes.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private struct Counts: ~Copyable {
    let failures = Atomic<Int>(0)
    let done = Atomic<Int>(0)
    let refused = Atomic<Int>(0)
    let renames = Atomic<Int>(0)
    let mounts = Atomic<Int>(0)
    let kills = Atomic<Int>(0)
}
private let counts = Counts()

// What calls the kernel, or logs, is not inlined into the tests: a test would have the locals
// of every call in its frame, and a kernel stack has 16 KiB.

private func add(_ counter: borrowing Atomic<Int>) { counter.wrappingAdd(1, ordering: .relaxed) }
private func value(_ counter: borrowing Atomic<Int>) -> Int { counter.load(ordering: .relaxed) }
@inline(never) private func expect(_ isRight: Bool, _ what: StaticString) {
    if !isRight {
        add(counts.failures)
        log("    walk: \(what)")
    }
}

/// The bytes of a path in the source.
@_lifetime(immortal)
private func str(_ text: StaticString) -> RawSpan { text.bytes }

/// A path that is put together. A kernel stack is small, so only the cases about lengths
/// have long ones.
private typealias Text = PathText<64>
private typealias LongText = PathText<1100>

private struct PathText<let capacity: Int> {
    var bytes = InlineArray<capacity, UInt8>(repeating: 0)
    var count = 0

    init() {}
    init(_ text: StaticString) { add(text) }
    mutating func add(_ text: StaticString) {
        let from = text.bytes
        for index in 0..<from.byteCount { add(from.load(fromByteOffset: index, as: UInt8.self)) }
    }
    mutating func add(_ byte: UInt8) {
        bytes[count] = byte
        count += 1
    }
    mutating func add(_ byte: UInt8, times: Int) {
        for _ in 0..<times { add(byte) }
    }
    var span: RawSpan {
        @_lifetime(borrow self) borrowing get { bytes.span.bytes.extracting(0..<count) }
    }
}

private typealias Start = Use<Vnode>?

/// What one caller has, and the table of files that all share: its end is not built.
private struct Common: ~Copyable {
    let files: Use<DescriptorTable>
}

private func newCaller(
    _ common: borrowing Common, root: borrowing Use<Vnode>, current: borrowing Use<Vnode>, user: UInt32,
    isCapability: Bool = false
) throws(Errno) -> FileCaller {
    let credential = Credential(
        user: user, group: user, realUser: user, realGroup: user, savedUser: user, savedGroup: user,
        isInCapabilityMode: isCapability)
    guard let held = Ref(credential),
          let limits = Ref(Limits { _ in Limits.Limit(current: 100, maximum: 100) }),
          let directories = Ref(Directories(root: root.share(), current: current.share())) else { throw .ENOMEM }
    return FileCaller(held, limits, common.files.share(), Use(new: directories))
}

// MARK: What a case expects

private func failure(_ result: Failure) -> Int {
    if case .errno(let errno) = result { return Int(errno.rawValue) }
    return -1
}

@inline(never) private func expectError(
    _ errno: Errno, _ what: StaticString, _ context: inout Sleepable,
    _ body: (inout Sleepable) throws(Failure) -> Void
) {
    do throws(Failure) {
        try body(&context)
        add(counts.failures)
        log("    walk: \(what): done, not refused with \(errno.rawValue)")
    } catch {
        if error != .errno(errno) {
            add(counts.failures)
            log("    walk: \(what): error \(failure(error)), not \(errno.rawValue)")
        }
    }
}

@inline(never)
private func expectDone(_ what: StaticString, _ context: inout Sleepable, _ body: (inout Sleepable) throws(Failure) -> Void) {
    do throws(Failure) {
        try body(&context)
    } catch {
        add(counts.failures)
        log("    walk: \(what): error \(failure(error))")
    }
}

/// The number that a path leads to, or minus the error.
@inline(never) private func number(
    _ caller: borrowing FileCaller, _ from: borrowing Start, _ path: RawSpan, _ options: WalkOptions,
    _ context: inout Sleepable
) -> Int {
    do throws(Failure) {
        let found = try walk(from: from, path, options, caller, &context)
        let id = Int(found.object.id)
        found.end(&context)
        return id
    } catch {
        return -failure(error)
    }
}

@inline(never) private func find(
    _ caller: borrowing FileCaller, _ path: StaticString, _ context: inout Sleepable, _ options: WalkOptions = .none
) -> Int {
    let none: Start = nil
    return number(caller, none, path.bytes, options, &context)
}
private func refusal(_ errno: Errno) -> Int { -Int(errno.rawValue) }

@inline(never)
private func links(_ caller: borrowing FileCaller, _ path: StaticString, _ context: inout Sleepable) -> Int {
    let none: Start = nil
    do throws(Failure) {
        let found = try walk(from: none, path.bytes, .noFollow, caller, &context)
        let count = found.object.withShared(TreeFs.self, &context) { file, _ in Int(file.node.links) } ?? 0
        found.end(&context)
        return count
    } catch {
        return -failure(error)
    }
}

@inline(never)
private func mode(_ caller: borrowing FileCaller, _ path: StaticString, _ context: inout Sleepable) -> Int {
    let none: Start = nil
    do throws(Failure) {
        let found = try walk(from: none, path.bytes, .noFollow, caller, &context)
        let mode = found.object.withShared(TreeFs.self, &context) { file, _ in Int(file.node.mode) } ?? 0
        found.end(&context)
        return mode
    } catch {
        return -failure(error)
    }
}

@inline(never) private func setMode(
    _ caller: borrowing FileCaller, _ path: StaticString, _ new: UInt16, _ context: inout Sleepable
) {
    let none: Start = nil
    do throws(Failure) {
        let found = try walk(from: none, path.bytes, .noFollow, caller, &context)
        _ = found.object.withExclusive(TreeFs.self, &context) { file, _ in
            file.node.mode = new
            file.node.isDirty = true
        }
        found.end(&context)
    } catch {
        expect(false, "a mode could not be set")
    }
}

// The calls with their names as text, and their results ended.

@inline(never)
private func mkdir(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable, mode: UInt16 = 0o777)
    throws(Failure) {
    let none: Start = nil
    try createDirectory(from: none, path, mode: mode, caller, &context).end(&context)
}
@inline(never) private func touch(
    _ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable, _ options: CreateOptions = .none,
    mode: UInt16 = 0o666
) throws(Failure) {
    let none: Start = nil
    let opened = try openOrCreate(from: none, path, mode: mode, options, caller, &context)
    opened.take().end(&context)
}
@inline(never)
private func symlink(_ caller: borrowing FileCaller, _ text: RawSpan, _ path: RawSpan, _ context: inout Sleepable)
    throws(Failure) {
    let none: Start = nil
    try createSymbolicLink(to: text, from: none, path, caller, &context).end(&context)
}
@inline(never)
private func node(_ caller: borrowing FileCaller, _ type: NodeType, _ path: RawSpan, _ context: inout Sleepable)
    throws(Failure) {
    let none: Start = nil
    try createNode(type, from: none, path, mode: 0o666, caller, &context).end(&context)
}
@inline(never) private func hardLink(
    _ caller: borrowing FileCaller, _ source: RawSpan, _ path: RawSpan, _ context: inout Sleepable,
    _ options: LinkOptions = .none
) throws(Failure) {
    let none: Start = nil
    try createLink(from: none, source, to: none, path, options, caller, &context)
}
@inline(never)
private func remove(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable) throws(Failure) {
    let none: Start = nil
    try unlink(from: none, path, .none, caller, &context)
}
@inline(never)
private func rmdir(_ caller: borrowing FileCaller, _ path: RawSpan, _ context: inout Sleepable) throws(Failure) {
    let none: Start = nil
    try removeDirectory(from: none, path, .none, caller, &context)
}
@inline(never) private func move(
    _ caller: borrowing FileCaller, _ source: RawSpan, _ path: RawSpan, _ context: inout Sleepable,
    _ options: RenameOptions = .none
) throws(Failure) {
    let none: Start = nil
    try rename(from: none, source, to: none, path, options, caller, &context)
}

// MARK: Mounts

@inline(never) private func newMount(
    _ type: borrowing Ref<FileSystemType>, number: UInt64, on directory: consuming Use<Vnode>?, _ context: inout Sleepable
) throws(Errno) -> Ref<Mount> {
    var directory: Use<Vnode>? = directory
    let mount: Mount
    do throws(Errno) {
        mount = try Mount(TreeFs.self, type.share(), TreeFs.Volume(), number: number)
    } catch {
        directory.take()?.end(&context)
        throw error
    }
    return try addMount(mount, on: directory.take(), &context)
}

@inline(never)
private func rootOf(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) throws(Errno) -> Use<Vnode> {
    do throws(Refusal) { return try mount.object.vnode(treeRootNumber, .none, &context) } catch { throw .EIO }
}

// MARK: The rules of a path

@inline(never) private func testLengths(_ root: borrowing FileCaller, _ context: inout Sleepable) {
    let none: Start = nil
    let top = Int(treeRootNumber)
    // Names and paths too long.
    var long = LongText("a/")
    long.add(0x78, times: 255)
    expect(number(root, none, long.span, .none, &context) == refusal(.ENOENT), "a name of 255 bytes")
    long.add(0x78)
    expect(number(root, none, long.span, .none, &context) == refusal(.ENAMETOOLONG), "a name of 256 bytes")
    var path = LongText(".")
    path.add(0x2f, times: 1022)
    expect(number(root, none, path.span, .none, &context) == top, "a path of 1023 bytes")
    path.add(0x2f)
    expect(number(root, none, path.span, .none, &context) == refusal(.ENAMETOOLONG), "a path of 1024 bytes")
    var zero = LongText("a")
    zero.add(0)
    expect(number(root, none, zero.span, .none, &context) == refusal(.EINVAL), "a zero in a path")

}

@inline(never)
private func testPaths(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    let none: Start = nil
    let top = Int(treeRootNumber)
    expectDone("the tree", &context) { context throws(Failure) in
        try mkdir(root, str("a"), &context)
        try mkdir(root, str("a/b"), &context)
        try touch(root, str("a/f"), &context)
    }
    let a = find(root, "a", &context), b = find(root, "a/b", &context), f = find(root, "a/f", &context)
    expect(a > top && b > top && f > top, "the tree is not there")

    expect(find(root, "/", &context) == top && find(root, "///", &context) == top, "/")
    expect(find(root, ".", &context) == top && find(root, "..", &context) == top, ". and .. at the root")
    expect(find(root, "/..", &context) == top && find(root, "/../../a", &context) == a, "above the root")
    expect(find(root, "a/b/..", &context) == a && find(root, "a//b///", &context) == b, "slashes and ..")
    expect(find(root, "a/./b/.", &context) == b && find(root, "a/b/../../a/f", &context) == f, "dots")
    expect(find(root, "", &context) == refusal(.ENOENT), "an empty path")
    expect(find(root, "none", &context) == refusal(.ENOENT), "a name that is not there")
    expect(find(root, "none/x", &context) == refusal(.ENOENT), "a directory that is not there")
    expect(find(root, "a/f/", &context) == refusal(.ENOTDIR), "a file with a slash behind it")
    expect(find(root, "a/f/x", &context) == refusal(.ENOTDIR), "a file as a directory")
    expect(find(root, "a/f/.", &context) == refusal(.ENOTDIR), ". of a file")
    expect(find(root, "a/f/..", &context) == refusal(.ENOTDIR), ".. of a file")
    expect(find(root, "a/f", &context, .directory) == refusal(.ENOTDIR), "O_DIRECTORY on a file")
    expect(find(root, "a/b", &context, .directory) == b, "O_DIRECTORY on a directory")

    testLengths(root, &context)

    // From a descriptor.
    var at: Start = nil
    var file: Start = nil
    do throws(Failure) {
        at = try walk(from: none, str("a"), .none, root, &context)
        file = try walk(from: none, str("a/f"), .none, root, &context)
    } catch {
        expect(false, "no descriptors")
    }
    expect(number(root, at, str("b"), .none, &context) == b, "from a descriptor")
    expect(number(root, at, str(".."), .none, &context) == top, ".. from a descriptor")
    expect(number(root, at, str(""), .emptyPath, &context) == a, "an empty path with a descriptor")
    expect(number(root, at, str(""), .none, &context) == refusal(.ENOENT), "an empty path without the option")
    expect(number(root, file, str("x"), .none, &context) == refusal(.ENOTDIR), "from a file")
    expect(number(root, file, str(""), .emptyPath, &context) == f, "an empty path with a file")
    expect(number(root, file, str("/a"), .none, &context) == a, "an absolute path does not look at the descriptor")

    // Beneath.
    expect(number(root, at, str("b"), .beneath, &context) == b, "beneath")
    expect(number(root, at, str("b/.."), .beneath, &context) == a, "down and up, beneath")
    expect(number(root, at, str("b/../.."), .beneath, &context) == refusal(.ENOTCAPABLE), "out, beneath")
    expect(number(root, at, str(".."), .beneath, &context) == refusal(.ENOTCAPABLE), ".. of the start, beneath")
    expect(number(root, at, str("/a"), .beneath, &context) == refusal(.ENOTCAPABLE), "an absolute path, beneath")

    // Permission to search.
    expectDone("a closed directory", &context) { context throws(Failure) in
        try mkdir(root, str("closed"), &context, mode: 0o700)
        try mkdir(root, str("closed/in"), &context)
    }
    expect(find(user, "closed", &context) > 0, "a name that may be looked at")
    expect(find(user, "closed/in", &context) == refusal(.EACCES), "search without permission")
    expect(find(user, "closed/.", &context) == refusal(.EACCES), ". without permission")
    expect(find(user, "closed/..", &context) == refusal(.EACCES), ".. without permission")
    expect(find(user, "closed/none", &context) == refusal(.EACCES), "no look without permission")
    expect(find(root, "closed/in", &context) > 0, "the superuser searches")

    at.take()?.end(&context)
    file.take()?.end(&context)
}

@inline(never) private func testLongLinks(_ root: borrowing FileCaller, _ context: inout Sleepable) {
    let none: Start = nil
    // What a link says goes in front of the rest, which must still fit.
    var text = LongText()
    for _ in 0..<500 { text.add("./") }
    var rest = LongText("grows")
    for _ in 0..<20 { rest.add("/.") }
    expectDone("a long link", &context) { context throws(Failure) in
        try symlink(root, text.span, str("grows"), &context)
    }
    expect(number(root, none, rest.span, .none, &context) == refusal(.ENAMETOOLONG), "a path that grows too long")
    var tooLong = LongText()
    tooLong.add(0x78, times: 1024)
    expectError(.ENAMETOOLONG, "a text too long", &context) { context throws(Failure) in
        try symlink(root, tooLong.span, str("long"), &context)
    }
}

@inline(never) private func testLinks(_ root: borrowing FileCaller, _ context: inout Sleepable) {
    let none: Start = nil
    let b = find(root, "a/b", &context), f = find(root, "a/f", &context), a = find(root, "a", &context)
    expectDone("links", &context) { context throws(Failure) in
        try symlink(root, str("a/b"), str("toB"), &context)
        try symlink(root, str("/a/f"), str("a/toF"), &context)
        try symlink(root, str("a/f/"), str("slashed"), &context)
        try symlink(root, str(""), str("empty"), &context)
        try symlink(root, str("loop2"), str("loop1"), &context)
        try symlink(root, str("loop1"), str("loop2"), &context)
        try symlink(root, str(".."), str("a/b/up"), &context)
    }
    expect(find(root, "toB", &context) == b, "a link to a directory")
    expect(find(root, "toB/..", &context) == a, ".. behind a link")
    expect(find(root, "a/toF", &context) == f, "an absolute link")
    expect(find(root, "a/b/up/f", &context) == f, "a link to ..")
    let link = find(root, "toB", &context, .noFollow)
    expect(link > 0 && link != b, "a link that is not followed")
    expect(find(root, "toB/", &context, .noFollow) == b, "a link with a slash is followed")
    expect(find(root, "slashed", &context) == refusal(.ENOTDIR), "a link that ends in a slash, to a file")
    expect(find(root, "empty", &context) == refusal(.ENOENT), "an empty link")
    expect(find(root, "loop1", &context) == refusal(.ELOOP), "a loop of links")

    var at: Start = nil
    do throws(Failure) { at = try walk(from: none, str("a"), .none, root, &context) } catch { expect(false, "no a") }
    expect(number(root, at, str("toF"), .beneath, &context) == refusal(.ENOTCAPABLE), "an absolute link, beneath")
    expect(number(root, at, str("b/up"), .beneath, &context) == a, "a link up to the start, beneath")
    expect(number(root, at, str("b/up/.."), .beneath, &context) == refusal(.ENOTCAPABLE), "a link out, beneath")
    at.take()?.end(&context)

    // 32 links are followed, and no more: each leads to the next.
    var name = Text("chain/")
    expectDone("a chain of links", &context) { context throws(Failure) in
        try mkdir(root, str("chain"), &context)
        try touch(root, str("chain/0"), &context)
        for index in 1...33 {
            var target = Text()
            target.add(number: index - 1)
            var path = Text("chain/")
            path.add(number: index)
            try symlink(root, target.span, path.span, &context)
        }
    }
    name.add(number: 32)
    expect(number(root, none, name.span, .none, &context) == find(root, "chain/0", &context), "32 links")
    name = Text("chain/")
    name.add(number: 33)
    expect(number(root, none, name.span, .none, &context) == refusal(.ELOOP), "33 links")

    testLongLinks(root, &context)
}

extension PathText {
    mutating func add(number: Int) {
        if number >= 10 { add(number: number / 10) }
        add(UInt8(truncatingIfNeeded: 0x30 + number % 10))
    }
}

/// Another use of a directory that a walk has found.
private func shared(_ found: borrowing Start) throws(Errno) -> Use<Vnode> {
    switch found {
    case .some(let directory): return directory.share()
    case .none: throw .ENOENT
    }
}

@inline(never) private func testRoots(
    _ common: borrowing Common, _ top: borrowing Use<Vnode>, _ root: borrowing FileCaller, _ context: inout Sleepable
) throws(Errno) {
    let none: Start = nil
    var inner: Start = nil
    do throws(Failure) { inner = try walk(from: none, str("a"), .none, root, &context) } catch { throw .ENOENT }
    let a = find(root, "a", &context), b = find(root, "a/b", &context)

    // The root of a process: `..` stays there, and `/` is it.
    let directory = try shared(inner)
    let jailed = try newCaller(common, root: directory, current: directory, user: 0)
    expect(find(jailed, "/", &context) == a && find(jailed, "..", &context) == a, "a root of its own")
    expect(find(jailed, "/../../b", &context) == b, "above its own root")

    // Capability mode: only from a descriptor, and only downwards.
    let held = try newCaller(common, root: top, current: directory, user: 0, isCapability: true)
    directory.end(&context)
    expect(find(held, "b", &context) == refusal(.ECAPMODE), "AT_FDCWD in capability mode")
    expect(find(held, "/", &context) == refusal(.ECAPMODE), "an absolute path in capability mode, no descriptor")
    expect(number(held, inner, str("b"), .none, &context) == b, "from a descriptor in capability mode")
    expect(number(held, inner, str("b/.."), .none, &context) == a, "down and up in capability mode")
    expect(number(held, inner, str(".."), .none, &context) == refusal(.ENOTCAPABLE), "up in capability mode")
    expect(number(held, inner, str("/"), .none, &context) == refusal(.ENOTCAPABLE), "/ in capability mode")
    inner.take()?.end(&context)

    // A current directory that has been removed: nothing is in it, and nothing above.
    expectDone("a directory to remove", &context) { context throws(Failure) in try mkdir(root, str("gone"), &context) }
    var gone: Start = nil
    do throws(Failure) { gone = try walk(from: none, str("gone"), .none, root, &context) } catch { throw .ENOENT }
    let removed = try shared(gone)
    let lost = try newCaller(common, root: top, current: removed, user: 0)
    removed.end(&context)
    expectDone("removing it", &context) { context throws(Failure) in try rmdir(root, str("gone"), &context) }
    expect(find(lost, "x", &context) == refusal(.ENOENT), "a name in a removed directory")
    expect(find(lost, "..", &context) == refusal(.ENOENT), ".. of a removed directory")
    expect(find(lost, ".", &context) > 0, ". of a removed directory")
    expectError(.ENOENT, "a file in a removed directory", &context) { context throws(Failure) in
        try touch(lost, str("x"), &context)
    }
    expectError(.ENOENT, "a directory in a removed directory", &context) { context throws(Failure) in
        try mkdir(lost, str("x"), &context)
    }
    gone.take()?.end(&context)
}

// MARK: Changes

@inline(never)
private func testChanges(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    expectDone("a place to change", &context) { context throws(Failure) in
        try mkdir(root, str("c"), &context)
        try touch(root, str("c/f"), &context)
        try mkdir(root, str("c/d/"), &context)
        try mkdir(root, str("c/d/e"), &context)
    }
    expect(links(root, "c", &context) == 3 && links(root, "c/d", &context) == 3, "the links of directories")

    expectError(.EEXIST, "mkdir of a file", &context) { context throws(Failure) in try mkdir(root, str("c/f"), &context) }
    expectError(.EEXIST, "mkdir of a directory", &context) { context throws(Failure) in try mkdir(root, str("c/d"), &context) }
    expectError(.EEXIST, "mkdir of .", &context) { context throws(Failure) in try mkdir(root, str("c/."), &context) }
    expectError(.EEXIST, "mkdir of ..", &context) { context throws(Failure) in try mkdir(root, str("c/.."), &context) }
    expectError(.EISDIR, "mkdir of /", &context) { context throws(Failure) in try mkdir(root, str("/"), &context) }
    expectError(.ENOENT, "mkfifo with a slash", &context) { context throws(Failure) in try node(root, .fifo, str("c/new/"), &context) }
    expectError(.ENOENT, "a link with a slash", &context) { context throws(Failure) in
        try symlink(root, str("x"), str("c/new/"), &context)
    }
    expectError(.ENOTDIR, "mkdir in a file", &context) { context throws(Failure) in try mkdir(root, str("c/f/x"), &context) }
    expectError(.EPERM, "a device by a user", &context) { context throws(Failure) in
        try node(user, .characterDevice(3), str("c/dev"), &context)
    }
    expectError(.EINVAL, "a device of no number", &context) { context throws(Failure) in
        try node(root, .characterDevice(.max), str("c/dev"), &context)
    }
    expectDone("special files", &context) { context throws(Failure) in
        try node(root, .characterDevice(3), str("c/dev"), &context)
        try node(root, .fifo, str("c/fifo"), &context)
        try node(root, .socket, str("c/socket"), &context)
    }

    // Modes: the mask of the process, and no set-ID or sticky bit from `mkdir`.
    expectDone("modes", &context) { context throws(Failure) in
        try mkdir(root, str("c/modes"), &context, mode: 0o7777)
        try node(root, .fifo, str("c/modes/fifo"), &context)
        try touch(root, str("c/modes/file"), &context, mode: 0o7777)
    }
    expect(mode(root, "c/modes", &context) == 0o755, "the mode of mkdir")
    expect(mode(root, "c/modes/fifo", &context) == 0o644, "the mode of mkfifo")
    expect(mode(root, "c/modes/file", &context) == 0o6755, "the mode of open")
    setMode(root, "c/modes", 0o777, &context)
    expectDone("set-GID", &context) { context throws(Failure) in
        try touch(user, str("c/modes/theirs"), &context, mode: 0o2755)
    }
    expect(mode(root, "c/modes/theirs", &context) == 0o755, "set-GID of a group that they are not in")

}

@inline(never)
private func testRemoving(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    // Removing.
    expectError(.ENOENT, "unlink of nothing", &context) { context throws(Failure) in try remove(root, str("c/none"), &context) }
    expectError(.EPERM, "unlink of a directory", &context) { context throws(Failure) in try remove(root, str("c/d"), &context) }
    expectError(.EPERM, "unlink of .", &context) { context throws(Failure) in try remove(root, str("c/."), &context) }
    expectError(.EPERM, "unlink of ..", &context) { context throws(Failure) in try remove(root, str("c/d/.."), &context) }
    expectError(.EISDIR, "unlink of /", &context) { context throws(Failure) in try remove(root, str("/"), &context) }
    expectError(.ENOTDIR, "unlink of a file with a slash", &context) { context throws(Failure) in
        try remove(root, str("c/f/"), &context)
    }
    expectError(.ENOTEMPTY, "rmdir of a full directory", &context) { context throws(Failure) in
        try rmdir(root, str("c/d"), &context)
    }
    expectError(.ENOTDIR, "rmdir of a file", &context) { context throws(Failure) in try rmdir(root, str("c/f"), &context) }
    expectError(.EINVAL, "rmdir of .", &context) { context throws(Failure) in try rmdir(root, str("c/."), &context) }
    expectError(.EINVAL, "rmdir of ..", &context) { context throws(Failure) in try rmdir(root, str("c/d/.."), &context) }
    expectError(.EISDIR, "rmdir of /", &context) { context throws(Failure) in try rmdir(root, str("/"), &context) }
    expectDone("rmdir", &context) { context throws(Failure) in try rmdir(root, str("c/d/e/"), &context) }
    expect(links(root, "c/d", &context) == 2, "the links after rmdir")

}

@inline(never)
private func testHardLinks(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    // Hard links.
    expectError(.EPERM, "a link to a directory", &context) { context throws(Failure) in
        try hardLink(root, str("c/d"), str("c/again"), &context)
    }
    expectError(.EEXIST, "a link over a name", &context) { context throws(Failure) in
        try hardLink(root, str("c/f"), str("c/fifo"), &context)
    }
    expectError(.ENOENT, "a link with a slash", &context) { context throws(Failure) in
        try hardLink(root, str("c/f"), str("c/again/"), &context)
    }
    expectDone("a link", &context) { context throws(Failure) in
        try hardLink(root, str("c/f"), str("c/d/again"), &context)
    }
    expect(find(root, "c/d/again", &context) == find(root, "c/f", &context) && links(root, "c/f", &context) == 2,
           "two names of one file")
    expectDone("unlink", &context) { context throws(Failure) in try remove(root, str("c/d/again"), &context) }
    expect(links(root, "c/f", &context) == 1, "the links after unlink")
    expectDone("a link to a symbolic link", &context) { context throws(Failure) in
        try symlink(root, str("f"), str("c/to"), &context)
        try hardLink(root, str("c/to"), str("c/asLink"), &context)
        try hardLink(root, str("c/to"), str("c/asFile"), &context, .followSource)
    }
    expect(find(root, "c/asLink", &context, .noFollow) == find(root, "c/to", &context, .noFollow), "the link itself")
    expect(find(root, "c/asFile", &context, .noFollow) == find(root, "c/f", &context), "what the link leads to")

}

@inline(never)
private func testOpenCreate(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    // `open` with `O_CREAT`.
    expectError(.EEXIST, "O_EXCL on a file", &context) { context throws(Failure) in
        try touch(root, str("c/f"), &context, .exclusive)
    }
    expectError(.EEXIST, "O_EXCL on a link", &context) { context throws(Failure) in
        try touch(root, str("c/to"), &context, .exclusive)
    }
    expectError(.EMLINK, "O_NOFOLLOW on a link", &context) { context throws(Failure) in
        try touch(root, str("c/to"), &context, .noFollow)
    }
    expectError(.EISDIR, "O_CREAT on a directory", &context) { context throws(Failure) in try touch(root, str("c/d"), &context) }
    expectError(.EISDIR, "O_CREAT on .", &context) { context throws(Failure) in try touch(root, str("c/."), &context) }
    expectError(.EEXIST, "O_EXCL on .", &context) { context throws(Failure) in
        try touch(root, str("c/."), &context, .exclusive)
    }
    expectError(.ENOTDIR, "O_CREAT on a file with a slash", &context) { context throws(Failure) in
        try touch(root, str("c/f/"), &context)
    }
    expectError(.ENOENT, "O_CREAT with a slash", &context) { context throws(Failure) in
        try touch(root, str("c/new/"), &context)
    }
    expectDone("O_CREAT through links", &context) { context throws(Failure) in
        try symlink(root, str("d/made"), str("c/dangling"), &context)
        try symlink(root, str("dangling"), str("c/twice"), &context)
        try touch(root, str("c/twice"), &context)
        try touch(root, str("c/to"), &context)
    }
    expect(find(root, "c/d/made", &context) > 0, "a file made through links")

    // Permission to write, and what is there comes first.
    expectError(.EEXIST, "an existing name, without permission", &context) { context throws(Failure) in
        try mkdir(user, str("c/d"), &context)
    }
    expectError(.EACCES, "mkdir without permission", &context) { context throws(Failure) in
        try mkdir(user, str("c/theirs"), &context)
    }
    expectError(.EACCES, "unlink without permission", &context) { context throws(Failure) in
        try remove(user, str("c/f"), &context)
    }
    expectError(.ENOENT, "unlink of nothing, without permission", &context) { context throws(Failure) in
        try remove(user, str("c/none"), &context)
    }
    expectError(.EACCES, "a new file without permission", &context) { context throws(Failure) in
        try touch(user, str("c/theirs"), &context)
    }
    expectDone("an existing file without permission to write the directory", &context) { context throws(Failure) in
        try touch(user, str("c/f"), &context)
    }

}

@inline(never)
private func testSticky(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    // The sticky bit: only the owner of the file or of the directory.
    expectDone("a sticky directory", &context) { context throws(Failure) in
        try mkdir(root, str("sticky"), &context)
    }
    setMode(root, "sticky", 0o1777, &context)
    expectDone("files in it", &context) { context throws(Failure) in
        try touch(root, str("sticky/roots"), &context)
        try mkdir(root, str("sticky/dir"), &context)
        try touch(user, str("sticky/users"), &context)
    }
    expectError(.EPERM, "unlink in a sticky directory", &context) { context throws(Failure) in
        try remove(user, str("sticky/roots"), &context)
    }
    expectError(.EPERM, "rmdir in a sticky directory", &context) { context throws(Failure) in
        try rmdir(user, str("sticky/dir"), &context)
    }
    expectError(.EPERM, "rename from a sticky directory", &context) { context throws(Failure) in
        try move(user, str("sticky/roots"), str("sticky/other"), &context)
    }
    expectError(.EPERM, "rename over a file in a sticky directory", &context) { context throws(Failure) in
        try move(user, str("sticky/users"), str("sticky/roots"), &context)
    }
    expectDone("their own file", &context) { context throws(Failure) in
        try move(user, str("sticky/users"), str("sticky/renamed"), &context)
        try remove(user, str("sticky/renamed"), &context)
    }
}

// MARK: Rename

@inline(never)
private func testRename(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    expectDone("a place to rename in", &context) { context throws(Failure) in
        try mkdir(root, str("r"), &context)
        try mkdir(root, str("r/x"), &context)
        try mkdir(root, str("r/x/deep"), &context)
        try mkdir(root, str("r/y"), &context)
        try touch(root, str("r/one"), &context)
        try touch(root, str("r/two"), &context)
    }
    let one = find(root, "r/one", &context)
    expectDone("rename of a file", &context) { context throws(Failure) in
        try move(root, str("r/one"), str("r/first"), &context)
    }
    expect(find(root, "r/first", &context) == one && find(root, "r/one", &context) == refusal(.ENOENT), "renamed")
    expectError(.ENOENT, "rename of nothing", &context) { context throws(Failure) in
        try move(root, str("r/none"), str("r/else"), &context)
    }
    expectError(.EEXIST, "no replacing", &context) { context throws(Failure) in
        try move(root, str("r/first"), str("r/two"), &context, .noReplace)
    }
    expectDone("rename over a file, into another directory", &context) { context throws(Failure) in
        try move(root, str("r/first"), str("r/y/to"), &context)
        try touch(root, str("r/y/over"), &context)
        try hardLink(root, str("r/y/over"), str("r/kept"), &context)
        try move(root, str("r/y/to"), str("r/y/over"), &context)
    }
    expect(find(root, "r/y/over", &context) == one && links(root, "r/kept", &context) == 1, "the replaced file")

    // Two names of one file: nothing happens.
    expectDone("two names of one file", &context) { context throws(Failure) in
        try hardLink(root, str("r/two"), str("r/same"), &context)
        try hardLink(root, str("r/two"), str("r/y/same"), &context)
        try move(root, str("r/two"), str("r/same"), &context)
        try move(root, str("r/two"), str("r/y/same"), &context)
    }
    expect(links(root, "r/two", &context) == 3 && find(root, "r/same", &context) == find(root, "r/y/same", &context),
           "two names of one file")

}

@inline(never)
private func testRenameErrors(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    expectError(.ENOTDIR, "a file with a slash", &context) { context throws(Failure) in
        try move(root, str("r/two/"), str("r/else"), &context)
    }
    expectError(.ENOENT, "to a new name with a slash", &context) { context throws(Failure) in
        try move(root, str("r/two"), str("r/else/"), &context)
    }
    expectError(.ENOTDIR, "to a file with a slash", &context) { context throws(Failure) in
        try move(root, str("r/two"), str("r/kept/"), &context)
    }
    expectError(.EISDIR, "a file over a directory", &context) { context throws(Failure) in
        try move(root, str("r/two"), str("r/y"), &context)
    }
    expectError(.ENOTDIR, "a directory over a file", &context) { context throws(Failure) in
        try move(root, str("r/y"), str("r/two"), &context)
    }
    expectError(.ENOTEMPTY, "over a full directory", &context) { context throws(Failure) in
        try move(root, str("r/x"), str("r/y"), &context)
    }
    expectError(.EINVAL, "of .", &context) { context throws(Failure) in
        try move(root, str("r/x/."), str("r/else"), &context)
    }
    expectError(.EINVAL, "to ..", &context) { context throws(Failure) in
        try move(root, str("r/x"), str("r/x/deep/.."), &context)
    }
    expectError(.EISDIR, "of /", &context) { context throws(Failure) in
        try move(root, str("/"), str("r/else"), &context)
    }
    expectError(.EINVAL, "a directory to /", &context) { context throws(Failure) in
        try move(root, str("r/x"), str("/"), &context)
    }
    expectError(.EINVAL, "into itself", &context) { context throws(Failure) in
        try move(root, str("r/x"), str("r/x/in"), &context)
    }
    expectError(.EINVAL, "into below itself", &context) { context throws(Failure) in
        try move(root, str("r"), str("r/x/deep/in"), &context)
    }
    expectError(.ENOTEMPTY, "over what is above", &context) { context throws(Failure) in
        try move(root, str("r/x/deep"), str("r/x"), &context)
    }
    expectError(.ENOTEMPTY, "over what is far above", &context) { context throws(Failure) in
        try move(root, str("r/x/deep"), str("r"), &context)
    }
    expectError(.EISDIR, "a file over what is above", &context) { context throws(Failure) in
        try touch(root, str("r/x/deep/file"), &context)
        try move(root, str("r/x/deep/file"), str("r/x"), &context)
    }

}

@inline(never)
private func testRenameMoves(_ root: borrowing FileCaller, _ user: borrowing FileCaller, _ context: inout Sleepable) {
    // A directory goes elsewhere: its `..` and the links of both follow.
    expectDone("a directory moves", &context) { context throws(Failure) in
        try mkdir(root, str("r/y/empty"), &context)
        try move(root, str("r/x/deep"), str("r/y/empty/"), &context)
    }
    expect(find(root, "r/y/empty/..", &context) == find(root, "r/y", &context), ".. of a moved directory")
    expect(links(root, "r/x", &context) == 2 && links(root, "r/y", &context) == 3, "links after a move")
    expect(find(root, "r/y/empty/file", &context) > 0, "what is in a moved directory")

    // A directory that moves needs permission to be written, for its `..`.
    expectDone("a place for a user", &context) { context throws(Failure) in
        try mkdir(root, str("r/open"), &context)
        try mkdir(root, str("r/open/roots"), &context)
        try mkdir(root, str("r/open/to"), &context)
    }
    setMode(root, "r/open", 0o777, &context)
    setMode(root, "r/open/to", 0o777, &context)
    expectError(.EACCES, "moving an unwritable directory", &context) { context throws(Failure) in
        try move(user, str("r/open/roots"), str("r/open/to/roots"), &context)
    }
    expectDone("renaming it in place", &context) { context throws(Failure) in
        try move(user, str("r/open/roots"), str("r/open/still"), &context)
    }
    expectError(.EACCES, "rename without permission", &context) { context throws(Failure) in
        try move(user, str("r/two"), str("r/open/two"), &context)
    }
    expectError(.EACCES, "rename into without permission", &context) { context throws(Failure) in
        try move(user, str("r/open/still"), str("r/still"), &context)
    }
}

// MARK: Mounts and read-only

@inline(never) private func testMounted(
    _ type: borrowing Ref<FileSystemType>, _ mount: borrowing Ref<Mount>, _ root: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Errno) {
    let none: Start = nil
    expectDone("a place to mount", &context) { context throws(Failure) in
        try mkdir(root, str("m"), &context)
        try mkdir(root, str("m/point"), &context)
        try touch(root, str("m/point/below"), &context)
        try touch(root, str("m/file"), &context)
    }
    let m = find(root, "m", &context), point = find(root, "m/point", &context)
    var covered: Start = nil
    do throws(Failure) { covered = try walk(from: none, str("m/point"), .none, root, &context) } catch { throw .ENOENT }
    let upper: Ref<Mount>
    switch covered {
    case .some(let directory): upper = try newMount(type, number: 11, on: directory.share(), &context)
    case .none: throw .ENOENT
    }
    expectDone("a file above", &context) { context throws(Failure) in
        try touch(root, str("m/point/above"), &context)
        try mkdir(root, str("m/point/d"), &context)
    }
    expect(find(root, "m/point", &context) == Int(treeRootNumber), "across a mount")
    expect(find(root, "m/point/..", &context) == m, ".. across a mount")
    expect(find(root, "m/point/d/../..", &context) == m, "out of a mount")
    expect(find(root, "m/point/below", &context) == refusal(.ENOENT), "what is covered")
    // As on stock: a walk that begins in the covered directory stays there.
    expect(number(root, covered, str("below"), .none, &context) > 0, "from the covered directory")
    expectError(.EXDEV, "a link across mounts", &context) { context throws(Failure) in
        try hardLink(root, str("m/file"), str("m/point/link"), &context)
    }
    expectError(.EXDEV, "a rename across mounts", &context) { context throws(Failure) in
        try move(root, str("m/file"), str("m/point/file"), &context)
    }
    expectError(.EXDEV, "a rename of a mount point", &context) { context throws(Failure) in
        try move(root, str("m/point"), str("m/elsewhere"), &context)
    }
    expectError(.EXDEV, "a rename over a mount point", &context) { context throws(Failure) in
        try mkdir(root, str("m/empty"), &context)
        try move(root, str("m/empty"), str("m/point"), &context)
    }
    expectError(.EBUSY, "rmdir of a mount point", &context) { context throws(Failure) in
        try rmdir(root, str("m/point"), &context)
    }
    expectError(.EEXIST, "mkdir of a mount point", &context) { context throws(Failure) in
        try mkdir(root, str("m/point"), &context)
    }

    // Read-only: what is there, or not, comes first.
    try remountMount(upper, isReadOnly: true, &context)
    expectError(.EEXIST, "mkdir of a name, read-only", &context) { context throws(Failure) in
        try mkdir(root, str("m/point/d"), &context)
    }
    expectError(.EROFS, "mkdir, read-only", &context) { context throws(Failure) in
        try mkdir(root, str("m/point/new"), &context)
    }
    expectError(.ENOENT, "unlink of nothing, read-only", &context) { context throws(Failure) in
        try remove(root, str("m/point/none"), &context)
    }
    expectError(.EROFS, "unlink, read-only", &context) { context throws(Failure) in
        try remove(root, str("m/point/above"), &context)
    }
    expectError(.EROFS, "rmdir, read-only", &context) { context throws(Failure) in
        try rmdir(root, str("m/point/d"), &context)
    }
    expectError(.EROFS, "rename, read-only", &context) { context throws(Failure) in
        try move(root, str("m/point/above"), str("m/point/d/above"), &context)
    }
    expectError(.EROFS, "a new file, read-only", &context) { context throws(Failure) in
        try touch(root, str("m/point/new"), &context)
    }
    expectDone("an existing file, read-only", &context) { context throws(Failure) in
        try touch(root, str("m/point/above"), &context)
    }
    try remountMount(upper, isReadOnly: false, &context)
    try removeMount(upper, isForced: false, &context)
    expect(find(root, "m/point", &context) == point, "after the unmount")
    covered.take()?.end(&context)
}

// MARK: Trying again, and errors

@inline(never)
private func testAnswers(_ mount: borrowing Ref<Mount>, _ root: borrowing FileCaller, _ context: inout Sleepable) {
    expectDone("a place to fail in", &context) { context throws(Failure) in
        try mkdir(root, str("e"), &context)
        try mkdir(root, str("e/d"), &context)
        try touch(root, str("e/f"), &context)
        try symlink(root, str("f"), str("e/l"), &context)
    }
    var retries = value(treeCounts.retries)
    // Each step says once to try again: the call is done all the same, and the filesystem
    // did its work between.
    func again(_ step: TreeStep, _ context: inout Sleepable, _ body: (inout Sleepable) throws(Failure) -> Void) {
        mount.object[volumeOf: TreeFs.self].failNext(step, nil)
        expectDone("a call that is to be tried again", &context, body)
        expect(value(treeCounts.retries) == retries + 1, "no work before the second try")
        retries = value(treeCounts.retries)
    }
    func forget(_ name: StaticString, _ context: inout Sleepable) {
        let id = find(root, name, &context)
        if id > 0 { mount.object.reclaim(UInt64(id), &context) }
    }
    again(.lookup, &context) { context throws(Failure) in expect(find(root, "e/f", &context) > 0, "a lookup again") }
    again(.readLink, &context) { context throws(Failure) in expect(find(root, "e/l", &context) > 0, "a link again") }
    again(.readLink, &context) { context throws(Failure) in try touch(root, str("e/l"), &context) }
    forget("e/f", &context)
    again(.node, &context) { context throws(Failure) in expect(find(root, "e/f", &context) > 0, "a node again") }
    again(.find, &context) { context throws(Failure) in try mkdir(root, str("e/new"), &context) }
    again(.create, &context) { context throws(Failure) in try touch(root, str("e/made"), &context) }
    again(.link, &context) { context throws(Failure) in
        try hardLink(root, str("e/f"), str("e/second"), &context)
    }
    again(.remove, &context) { context throws(Failure) in try remove(root, str("e/second"), &context) }
    again(.remove, &context) { context throws(Failure) in try rmdir(root, str("e/new"), &context) }
    again(.rename, &context) { context throws(Failure) in
        try move(root, str("e/made"), str("e/d/made"), &context)
    }
    again(.find, &context) { context throws(Failure) in
        try move(root, str("e/d/made"), str("e/made"), &context)
    }

    // An error of the filesystem is the call's.
    func fails(_ step: TreeStep, _ context: inout Sleepable, _ body: (inout Sleepable) throws(Failure) -> Void) {
        mount.object[volumeOf: TreeFs.self].failNext(step, .EIO)
        expectError(.EIO, "an error of the filesystem", &context, body)
        mount.object[volumeOf: TreeFs.self].failNext(.none, nil)
    }
    fails(.lookup, &context) { context throws(Failure) in
        let none: Start = nil
        try walk(from: none, str("e/f"), .none, root, &context).end(&context)
    }
    fails(.create, &context) { context throws(Failure) in try touch(root, str("e/failed"), &context) }
    fails(.remove, &context) { context throws(Failure) in try remove(root, str("e/f"), &context) }
    fails(.rename, &context) { context throws(Failure) in
        try move(root, str("e/f"), str("e/d/f"), &context)
    }
    expect(find(root, "e/f", &context) > 0 && find(root, "e/failed", &context) == refusal(.ENOENT),
           "a failed call changed something")

    // Without memory: at every allocation in turn, and nothing is left behind.
    for first in 1..<40 {
        failAllocations(UInt64(first))
        do throws(Failure) {
            var path = Text("e/oom")
            path.add(number: first)
            try mkdir(root, path.span, &context)
            try symlink(root, str("d"), str("e/oomLink"), &context)
            var through = Text("e/oomLink/x")
            through.add(number: first)
            try touch(root, through.span, &context)
            try move(root, through.span, str("e/oomFile"), &context)
        } catch {
            if error != .errno(.ENOMEM) { expect(false, "another error without memory") }
        }
        failAllocations(0)
        var path = Text("e/oom")
        path.add(number: first)
        var through = Text("e/d/x")
        through.add(number: first)
        let none: Start = nil
        do throws(Failure) { try removeDirectory(from: none, path.span, .none, root, &context) } catch {}
        do throws(Failure) { try remove(root, through.span, &context) } catch {}
        do throws(Failure) { try remove(root, str("e/oomLink"), &context) } catch {}
        do throws(Failure) { try remove(root, str("e/oomFile"), &context) } catch {}
    }
    expect(links(root, "e", &context) == 3 && links(root, "e/d", &context) == 2, "links after the failures")
}

// MARK: The disk

/// The tree is a tree, and the links are what the names say. Everything has been written.
@inline(never) private func checkDisk(_ mount: borrowing Ref<Mount>, _ context: inout Sleepable) throws(Errno) {
    try remountMount(mount, isReadOnly: true, &context)
    var fault: StaticString? = nil
    mount.object[volumeOf: TreeFs.self].disk.withLock(&context) { disk, _ in
        for entry in 0..<treeEntries where disk.entries[entry].directory != 0 {
            let directory = disk.inodes[Int(disk.entries[entry].directory)]
            let target = disk.inodes[Int(disk.entries[entry].id)]
            if !directory.isUsed || directory.kind != .directory { fault = "an entry in no directory" }
            if !target.isUsed { fault = "an entry to a free number" }
            if target.kind != disk.entries[entry].kind { fault = "an entry of another kind" }
        }
        for id in 1..<treeInodes where disk.inodes[id].isUsed {
            let inode = disk.inodes[id]
            var names = 0, below = 0
            for entry in 0..<treeEntries where disk.entries[entry].directory != 0 {
                if disk.entries[entry].id == UInt64(id) {
                    names += 1
                    if inode.kind == .directory && disk.entries[entry].directory != inode.parent {
                        fault = "a directory with another parent"
                    }
                }
                if disk.entries[entry].directory == UInt64(id) && disk.entries[entry].kind == .directory { below += 1 }
            }
            if inode.kind == .directory {
                if names != (id == Int(treeRootNumber) ? 0 : 1) { fault = "a directory without just one name" }
                if inode.links != UInt32(2 + below) { fault = "a directory with wrong links" }
                // Up to the root in no more steps than there are files.
                var at = UInt64(id)
                var steps = 0
                while at != treeRootNumber && steps <= treeInodes {
                    at = disk.inodes[Int(at)].parent
                    steps += 1
                }
                if at != treeRootNumber { fault = "a loop of directories" }
            } else {
                if names == 0 { fault = "a file without a name is not freed" }
                if inode.links != UInt32(names) { fault = "a file with wrong links" }
            }
        }
    }
    if let fault { expect(false, fault) }
    try remountMount(mount, isReadOnly: false, &context)
}

// MARK: Everybody at once

private struct Load: Counted, ~Copyable {
    let references = RefCount()
    let type: Ref<FileSystemType>
    let top: Use<Vnode>
    let files: Use<DescriptorTable>
    let seeds = Atomic<UInt64>(1)
    let isOver = Atomic<Bool>(false)
    init(_ type: consuming Ref<FileSystemType>, _ top: consuming Use<Vnode>, _ files: consuming Use<DescriptorTable>) {
        self.type = type
        self.top = top
        self.files = files
    }
}

private var workerCount: Int { 7 }
/// Half a stack, for all from a thread's start down to a filesystem's `rename`.
private var deepestRename: Int { 8 << 10 }

/// One to three of the few names, under "l".
private func addPath(_ text: inout Text, _ random: inout UInt64) {
    text.add("/l")
    let depth = 1 + random % 3
    random >>= 2
    for _ in 0..<depth {
        text.add(0x2f)
        text.add(UInt8(truncatingIfNeeded: 0x61 + random % 3))
        random >>= 2
    }
}

private func isAllowed(_ failure: Failure) -> Bool {
    guard case .errno(let errno) = failure else { return false }
    switch errno {
    case .ENOENT, .EEXIST, .ENOTDIR, .ENOTEMPTY, .EISDIR, .EINVAL, .EPERM, .EBUSY, .EXDEV, .ENOMEM, .ELOOP, .ENOSPC,
         .EROFS, .ENOTCAPABLE, .EBADF:
        return true
    default: return false
    }
}

private enum Worker: ThreadBody {
    static func run(_ load: consuming Ref<Load>, _ context: inout Sleepable) {
        var random = load.object.seeds.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
        let caller: FileCaller
        do throws(Errno) {
            let common = Common(files: load.object.files.share())
            caller = try newCaller(common, root: load.object.top, current: load.object.top, user: 0)
        } catch {
            return
        }
        while !load.object.isOver.load(ordering: .relaxed) {
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            do throws(Failure) {
                try step(load.object, caller, random, &context)
                add(counts.done)
            } catch {
                add(counts.refused)
                if !isAllowed(error) {
                    add(counts.failures)
                    log("    walk: under load, error \(failure(error))")
                }
            }
        }
    }

    static func step(_ load: borrowing Load, _ caller: borrowing FileCaller, _ drawn: UInt64, _ context: inout Sleepable)
        throws(Failure) {
        var random = drawn >> 8
        var path = Text(), other = Text()
        addPath(&path, &random)
        addPath(&other, &random)
        let none: Start = nil
        switch drawn & 15 {
        case 0, 1: try mkdir(caller, path.span, &context)
        case 2: try touch(caller, path.span, &context, drawn & 16 == 0 ? .none : .exclusive)
        case 3: try hardLink(caller, path.span, other.span, &context)
        case 4: try remove(caller, path.span, &context)
        case 5, 6: try rmdir(caller, path.span, &context)
        case 7, 8, 9:
            try move(caller, path.span, other.span, &context)
            add(counts.renames)
        case 10:
            // A link that may lead anywhere, up or down.
            var target = Text(drawn & 16 == 0 ? ".." : "/l")
            if drawn & 32 != 0 { target.add("/a") }
            try symlink(caller, target.span, path.span, &context)
        case 11:
            path.add("/..")
            if drawn & 16 != 0 { path.add("/b/../..") }
            try walk(from: none, path.span, .none, caller, &context).end(&context)
        case 12:
            // Beneath "l", while directories move.
            let start: Start = try walk(from: none, str("/l"), .none, caller, &context)
            var beneath = Text("a/b/../../a/..")
            if drawn & 16 != 0 { beneath.add("/../b") }
            var failure: Failure? = nil
            do throws(Failure) {
                try walk(from: start, beneath.span, .beneath, caller, &context).end(&context)
            } catch {
                failure = error
            }
            var kept = consume start
            kept.take()?.end(&context)
            if let failure { throw failure }
        case 13:
            let found = try walk(from: none, path.span, drawn & 16 == 0 ? .none : .noFollow, caller, &context)
            // `revoke`: whoever walks, changes or renames meets a dead vnode.
            if drawn & 0xe0 == 0 {
                kill(found, &context)
                add(counts.kills)
            }
            found.end(&context)
        case 14:
            // Mounted, used and unmounted again.
            if drawn & 0x30 != 0 { return }
            try mountAndUnmount(load, caller, path.span, drawn & 64 != 0, &context)
        default:
            try move(caller, path.span, other.span, &context, .noReplace)
        }
    }

    static func mountAndUnmount(
        _ load: borrowing Load, _ caller: borrowing FileCaller, _ path: RawSpan, _ isForced: Bool,
        _ context: inout Sleepable
    ) throws(Failure) {
        let none: Start = nil
        let directory = try walk(from: none, path, .directory, caller, &context)
        let upper: Ref<Mount>
        do throws(Errno) {
            upper = try newMount(load.type, number: 12, on: directory, &context)
        } catch {
            throw .errno(error)
        }
        add(counts.mounts)
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
        do throws(Errno) {
            try removeMount(upper, isForced: isForced, &context)
        } catch {
            do throws(Errno) {
                try removeMount(upper, isForced: true, &context)
            } catch {
                expect(false, "a forced unmount failed")
            }
        }
    }
}

@inline(never) private func spawnAll(_ load: borrowing Ref<Load>, _ count: Int, _ context: inout Sleepable,
                      _ then: (inout Sleepable) -> Void) throws(Errno) {
    if count == 0 { return then(&context) }
    let thread = try spawn(Worker.self, load.share(), ThreadName("walk", count), priority: 120, &context)
    do throws(Errno) {
        try spawnAll(load, count - 1, &context, then)
    } catch {
        load.object.isOver.store(true, ordering: .relaxed)
        thread.join(&context)
        throw error
    }
    thread.join(&context)
}

@inline(never)
private func testLoad(_ mount: borrowing Ref<Mount>, _ load: borrowing Ref<Load>, _ context: inout Sleepable)
    throws(Errno) {
    mount.object[volumeOf: TreeFs.self].isRough.store(true, ordering: .relaxed)
    try spawnAll(load, workerCount, &context) { context in
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000 * 700, &context)
        failAllocations(13, every: true)
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000 * 300, &context)
        failAllocations(0)
        load.object.isOver.store(true, ordering: .relaxed)
        // Before the workers are waited for: a walk round a loop of links takes a hundred
        // steps, and would begin again for long when every step may ask for that.
        mount.object[volumeOf: TreeFs.self].isRough.store(false, ordering: .relaxed)
    }
}

// MARK: All of it

/// `..` at the roots of mounts.
@inline(never) private func testAboveMounts(
    _ common: borrowing Common, _ type: borrowing Ref<FileSystemType>, _ mount: borrowing Ref<Mount>,
    _ root: borrowing FileCaller, _ context: inout Sleepable
) throws(Errno) {
    let none: Start = nil
    let point = find(root, "m/point", &context), m = find(root, "m", &context)
    let covered: Use<Vnode>
    do throws(Failure) { covered = try walk(from: none, str("m/point"), .none, root, &context) } catch { throw .ENOENT }
    let upper = try newMount(type, number: 13, on: covered.share(), &context)
    expect(point != Int(treeRootNumber), "the covered directory has the number of a root")

    // A process whose root is covered: `..` stays in it, as `/` does.
    let below = try newCaller(common, root: covered, current: covered, user: 0)
    expect(find(below, "/", &context) == point && find(below, "/..", &context) == point, ".. at a covered root")
    expect(find(below, "/../below", &context) > 0, "a name behind .. at a covered root")
    covered.end(&context)

    // The lower filesystem says to try again, on a way that began in the upper one.
    var top: Start = try rootOf(upper, &context)
    let retries = value(treeCounts.retries)
    mount.object[volumeOf: TreeFs.self].failNext(.lookup, nil)
    expect(number(root, top, str(".."), .none, &context) == m, ".. out of a mount, again")
    expect(value(treeCounts.retries) == retries + 1, "no work before the second try out of a mount")

    try removeMount(upper, isForced: true, &context)
    expect(number(root, top, str(".."), .none, &context) == refusal(.ENOTDIR), ".. of a root that is gone")
    top.take()?.end(&context)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testWalk(_ context: inout Sleepable) {
    var isDone = false
    do throws(Errno) {
        guard let type = Ref(FileSystemType(TreeFs.self)), let table = Ref(try DescriptorTable()) else { throw .ENOMEM }
        // One use is kept: else the ender frees it while the next test counts memory.
        let common = Common(files: Use(new: table))
        _ = common.files.share().leak()
        let mount = try newMount(type, number: 10, on: nil, &context)
        do throws(Errno) {
            let top = try rootOf(mount, &context)
            let root = try newCaller(common, root: top, current: top, user: 0)
            let user = try newCaller(common, root: top, current: top, user: 1000)
            testPaths(root, user, &context)
            testLinks(root, &context)
            try testRoots(common, top, root, &context)
            report("a path to a vnode", value(counts.failures) == 0)
            var before = value(counts.failures)
            testChanges(root, user, &context)
            testRemoving(root, user, &context)
            testHardLinks(root, user, &context)
            testOpenCreate(root, user, &context)
            testSticky(root, user, &context)
            testRename(root, user, &context)
            testRenameErrors(root, user, &context)
            testRenameMoves(root, user, &context)
            try testMounted(type, mount, root, &context)
            try testAboveMounts(common, type, mount, root, &context)
            testAnswers(mount, root, &context)
            try checkDisk(mount, &context)
            report("changes and rename", value(counts.failures) == before)
            before = value(counts.failures)
            expectDone("a place for the load", &context) { context throws(Failure) in
                try mkdir(root, str("l"), &context)
            }
            guard let load = Ref(Load(type.share(), top.share(), common.files.share())) else { throw .ENOMEM }
            try testLoad(mount, load, &context)
            _ = consume load
            finishDropped(&context)
            try checkDisk(mount, &context)
            top.end(&context)
            isDone = value(counts.failures) == before
        } catch {
            log("    walk: error \(error.rawValue)")
        }
        // The callers' directories are dropped, and end on the ender.
        finishDropped(&context)
        try removeMount(mount, isForced: true, &context)
    } catch {
        log("    walk: error \(error.rawValue)")
    }
    finishDropped(&context)
    log("    under load: \(value(counts.done)) calls done, \(value(counts.refused)) refused, \(value(counts.renames)) renames, \(value(counts.mounts)) mounts, \(value(counts.kills)) killed")
    log("    \(value(treeCounts.retries)) retries, \(value(treeCounts.lastUses)) last uses, \(value(treeCounts.freed)) files freed, \(value(treeCounts.settles)) settles")
    // With four vnodes locked. A filesystem on a disk goes deeper, and so may an interrupt.
    log("    a rename had \(value(treeCounts.deepest)) bytes of the stack in use")
    let isShallow = value(treeCounts.deepest) <= deepestRename
    var tries = 0
    while (value(treeCounts.volumes) != value(treeCounts.endedVolumes)
        || value(treeCounts.nodes) != value(treeCounts.endedNodes)) && tries < 1000 {
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
        tries += 1
    }
    let isAllGone = value(treeCounts.nodes) == value(treeCounts.endedNodes)
        && value(treeCounts.volumes) == value(treeCounts.endedVolumes)
    if !isAllGone {
        log("    \(value(treeCounts.nodes)) nodes, \(value(treeCounts.endedNodes)) ended; \(value(treeCounts.volumes)) volumes, \(value(treeCounts.endedVolumes)) ended")
    }
    report("the tree under load", isDone && isAllGone && isShallow && value(treeCounts.failures) == 0 && value(counts.failures) == 0)
}
