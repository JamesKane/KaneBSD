// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Vfs

// What the file system's calls share: a path copied in, where a relative one starts, and the
// walk to a file. The order is stock's `namei`: the path is read, then the descriptor looked
// at, and then the walk goes.

/// Room for a path, which is too much for the stack.
func makePathRoom() throws(Errno) -> Table<InlineArray<1024, UInt8>> {
    var table = try Table<InlineArray<1024, UInt8>>(capacity: 1)
    try table.append(InlineArray(repeating: 0))
    return table
}

/// A program's path, or a link's text, in the kernel's memory.
struct PathText: ~Copyable {
    private let buffer: Table<InlineArray<1024, UInt8>>
    let count: Int

    fileprivate init(_ buffer: consuming Table<InlineArray<1024, UInt8>>, _ count: Int) {
        self.buffer = buffer
        self.count = count
    }

    var isEmpty: Bool { count == 0 }
    var isAbsolute: Bool { count > 0 && buffer[0][0] == 0x2f }

    borrowing func withBytes<R: ~Copyable, E: Error>(_ body: (RawSpan) throws(E) -> R) throws(E) -> R {
        try body(buffer[0].span.bytes.extracting(0..<count))
    }
}

/// `EFAULT`, `ENAMETOOLONG` for stock's `MAXPATHLEN` without a zero, `ENOMEM`.
@inline(never) func copyPath(
    _ from: UserInput, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> PathText {
    do throws(Errno) {
        var buffer = try makePathRoom()
        var elements = buffer[0].mutableSpan
        var into = elements.mutableBytes
        let count = try caller.space.object.copyInString(from, into: &into, &context)
        return PathText(buffer, count)
    } catch {
        throw .errno(error)
    }
}

/// Where a walk starts: a directory's vnode, or nil for the working directory and for a path
/// that does not ask.
struct Start: ~Copyable {
    var directory: Use<Vnode>? = nil
    /// What the descriptor allows, when that is less than everything.
    var limit: Allowances? = nil
    /// The descriptor has `FD_RESOLVE_BENEATH`, which what is opened from it gets too.
    var keepsBeneath = false

    mutating func end(_ context: inout Sleepable) { directory.take()?.end(&context) }
}

/// The start of `path` as `at` says it, with the rights `needed` of its descriptor. A
/// descriptor that allows less than everything keeps the walk beneath it, which `options`
/// then says. `EBADF`, `ENOTCAPABLE`, `ENOTDIR`.
@inline(never) func start(
    of at: PathAt, _ path: borrowing PathText, _ needed: CapabilityRights, _ options: inout WalkOptions,
    _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Start {
    var made = Start()
    if at.directory == PathAt.workingDirectory { return made }
    // Stock does not look at the descriptor of an absolute path, and refuses one that must
    // stay beneath it.
    if path.isAbsolute {
        if caller.file.credential.object.isInCapabilityMode || options.contains(.beneath) { throw .errno(.ENOTCAPABLE) }
        return made
    }
    var place = try or { () throws(Errno) in
        try caller.file.files.object.place(at.directory, needed | .CAP_LOOKUP, &context)
    }
    if let file = place.file.take() {
        made.directory = file.vnodeUse()
        file.end(&context)
    }
    var isDirectory = false
    var isVnode = false
    switch made.directory {
    case .some(let vnode):
        isVnode = true
        isDirectory = vnode.object.kind == .directory
    case .none: break
    }
    // With an empty path and leave for it the file itself is meant, which need be no
    // directory. The descriptor is judged before the path is found to be empty.
    let isItself = path.isEmpty && options.contains(.emptyPath)
    if !isVnode || (!isDirectory && !isItself) {
        made.end(&context)
        throw .errno(.ENOTDIR)
    }
    // `FD_RESOLVE_BENEATH`: the walk refuses an absolute path, and `..` above the start.
    if place.flags.contains(.resolveBeneath) {
        made.keepsBeneath = true
        options = options | .beneath
    }
    if let allowed = place.allowances.take(), allowed.isLimited {
        made.limit = consume allowed
        options = options | .beneath
    }
    return made
}

/// The file at `path` from `from`, with a use that the caller ends.
@inline(never) func find(
    _ from: borrowing Start, _ path: borrowing PathText, _ options: WalkOptions, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    try path.withBytes { (bytes) throws(Failure) -> Use<Vnode> in
        try walk(from: from.directory, bytes, options, caller.file, &context)
    }
}

/// Copies in a path, walks it, and lends the file to `body`.
@inline(never) func withFile(
    _ at: PathAt, _ needed: CapabilityRights, _ options: WalkOptions, _ caller: borrowing Caller,
    _ context: inout Sleepable, _ body: (borrowing Use<Vnode>, inout Sleepable) throws(Failure) -> Void
) throws(Failure) {
    let path = try copyPath(at.path, caller, &context)
    var options = options
    var from = try start(of: at, path, needed, &options, caller, &context)
    var found: Use<Vnode>? = nil
    var failure: Failure? = nil
    do throws(Failure) {
        found = try find(from, path, options, caller, &context)
        switch found {
        case .some(let vnode): try body(vnode, &context)
        case .none: break
        }
    } catch {
        failure = error
    }
    found.take()?.end(&context)
    from.end(&context)
    if let failure { throw failure }
}

/// The vnode of a descriptor, as stock's `getvnode`: `EINVAL` for a file that is on none.
/// With `refusesBeneath`, a descriptor that paths stay beneath is no place to move to:
/// `ENOTCAPABLE`.
@inline(never) func withVnode(
    of descriptor: Descriptor, _ needed: CapabilityRights, refusesBeneath: Bool = false, _ caller: borrowing Caller,
    _ context: inout Sleepable, _ body: (borrowing Use<Vnode>, inout Sleepable) throws(Failure) -> Void
) throws(Failure) {
    var place = try or { () throws(Errno) in try caller.file.files.object.place(descriptor, needed, &context) }
    guard let file = place.file.take() else { panic("a descriptor without a file") }
    let isRefused = refusesBeneath && place.flags.contains(.resolveBeneath)
    var vnode: Use<Vnode>? = file.vnodeUse()
    var failure: Failure? = nil
    do throws(Failure) {
        switch vnode {
        case .some(let vnode):
            if isRefused { throw .errno(.ENOTCAPABLE) }
            try body(vnode, &context)
        case .none: throw .errno(.EINVAL)
        }
    } catch {
        failure = error
    }
    vnode.take()?.end(&context)
    file.end(&context)
    if let failure { throw failure }
}

/// Writes `bytes` at `to`, as stock's `copyout`. `EFAULT`.
func send(_ bytes: RawSpan, to: UInt, _ caller: borrowing Caller, _ context: inout Sleepable) throws(Errno) {
    try caller.space.object.copyOut(bytes, to: try UserRange(to, count: bytes.byteCount), &context)
}
