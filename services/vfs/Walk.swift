// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// A path to a vnode (docs/lld/vnode-layer.md, Along a path). At most one vnode is locked at
// any time. The checks come in FreeBSD's order (`vfs_lookup.c`), so their errors are its.

extension Walked {
    /// For a walk for a change, which cannot end in a file or, but for `create`, in a dot.
    consuming func directory() -> Use<Vnode> {
        switch consume self {
        case .name(let node): return node
        case .dot(let node): return node
        case .file(let node): return node
        }
    }
}

/// What a call says about its path.
public struct WalkOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// A link that the path ends in is not followed: `O_NOFOLLOW`, `AT_SYMLINK_NOFOLLOW`.
    public static var noFollow: WalkOptions { WalkOptions(rawValue: 1) }
    /// An empty path is the descriptor itself: `AT_EMPTY_PATH`, `O_EMPTY_PATH`.
    public static var emptyPath: WalkOptions { WalkOptions(rawValue: 2) }
    /// Nothing above where the path starts: `AT_RESOLVE_BENEATH`, `O_RESOLVE_BENEATH`.
    public static var beneath: WalkOptions { WalkOptions(rawValue: 4) }
    /// The result must be a directory: `O_DIRECTORY`.
    public static var directory: WalkOptions { WalkOptions(rawValue: 8) }
}

/// What the walk is to come to.
enum Wanted: Equatable {
    /// The file.
    case file
    /// The directory of the last name, and the name: for a change.
    case create, remove, rename
}

enum Walked: ~Copyable {
    case file(Use<Vnode>)
    /// The name is in `tree.names[0]`, and `tree.firstHasSlash` says what was behind it.
    case name(in: Use<Vnode>)
    /// For `create`: the path ends in `.` or `..`, which is there.
    case dot(Use<Vnode>)
}

/// Stock's `MAXSYMLINKS`.
private var mostLinks: Int { 32 }

/// The directories that a walk that must stay beneath its start has been in. Their uses keep
/// their numbers from being another file's.
private struct Visited: ~Copyable {
    private var list: Table<Use<Vnode>>? = nil

    borrowing func contains(_ node: borrowing Use<Vnode>) -> Bool {
        switch list {
        case .some(let list):
            for index in 0..<list.count where isSame(list[index], node) { return true }
            return false
        case .none: return false
        }
    }

    /// `ENOMEM`.
    mutating func add(_ node: borrowing Use<Vnode>) throws(Errno) {
        if contains(node) { return }
        var table: Table<Use<Vnode>>
        if let old = list.take() {
            if old.count < old.capacity {
                table = old
            } else {
                var old = old
                do throws(Errno) {
                    table = try Table(capacity: old.capacity * 2)
                } catch {
                    list = consume old
                    throw error
                }
                while let use = old.popLast() { try table.append(use) }
            }
        } else {
            table = try Table(capacity: 8)
        }
        do throws(Errno) {
            try table.append(node.share())
        } catch {
            panic("a table with room is full")
        }
        list = consume table
    }

    mutating func end(_ context: inout Sleepable) {
        guard var table = list.take() else { return }
        while let use = table.popLast() { use.end(&context) }
    }
}

private func isSame(_ one: borrowing Use<Vnode>, _ other: borrowing Use<Vnode>) -> Bool {
    one.object.id == other.object.id && one.object.mount.address == other.object.mount.address
}

/// A world with room for its two names.
func makeTree(_ credential: consuming Ref<Credential>) throws(Refusal) -> VnodeTree {
    var names: Table<NameBytes> = try refusing { () throws(Errno) in try Table(capacity: 2) }
    for _ in 0..<2 { try refusing { () throws(Errno) in try names.append(NameBytes()) } }
    return VnodeTree(credential, names)
}

/// A walk with its copy of the path. It takes no uses: `begin` does, and then `end` gives
/// them back.
private func makeWalker(_ text: RawSpan, _ options: WalkOptions, _ credential: consuming Ref<Credential>)
    throws(Refusal) -> Walker {
    var buffer = PathBuffer(repeating: 0)
    let cursor = try refusing { () throws(Errno) in try PathCursor(text, into: &buffer) }
    var path: Table<PathBuffer> = try refusing { () throws(Errno) in try Table(capacity: 1) }
    try refusing { () throws(Errno) in try path.append(buffer) }
    return Walker(try makeTree(credential), options, path: path, cursor: cursor)
}

/// One walk, which `openOrCreate` can send on from a link that it found.
struct Walker: ~Copyable {
    var tree: VnodeTree
    private var path: Table<PathBuffer>
    private var linkText: Table<PathBuffer>? = nil
    private var cursor: PathCursor
    private let options: WalkOptions
    /// Where the walk stands: nil after a result has taken it.
    var current: Use<Vnode>? = nil
    private var root: Use<Vnode>? = nil
    private var jailRoot: Use<Vnode>? = nil
    private var start: Use<Vnode>? = nil
    private var visited = Visited()
    /// In capability mode, or with `beneath`.
    private var isStrict = false
    private var links = 0
    /// The last step was `..` at a root: it stays there, also below what is mounted on it.
    private var isAtTop = false
    /// The mount that was asked last, for `lookAgain`: only it understands the work.
    private(set) var asked: Ref<Mount>? = nil

    /// Copies the path. It takes no uses: `begin` does, and then `end` gives them back.
    init(_ tree: consuming VnodeTree, _ options: WalkOptions, path: consuming Table<PathBuffer>, cursor: PathCursor) {
        self.tree = tree
        self.options = options
        self.path = path
        self.cursor = cursor
    }

    /// Finds where to start. `descriptor` nil is `AT_FDCWD`.
    mutating func begin(
        _ descriptor: borrowing Use<Vnode>?, _ caller: borrowing FileCaller, _ context: inout Sleepable
    ) throws(Refusal) {
        if cursor.isEmpty && !options.contains(.emptyPath) { throw .errno(.ENOENT) }
        let isCapability = caller.credential.object.isInCapabilityMode
        if isCapability {
            switch descriptor {
            case .some: break
            case .none: throw .errno(.ECAPMODE)
            }
        }
        isStrict = isCapability || options.contains(.beneath)
        root = caller.directories.object.root(&context)
        jailRoot = caller.directories.object.jailRoot(&context)

        // Stock does not look at the descriptor of an absolute path.
        if cursor.isAbsolute(path[0]) {
            if isStrict { throw .errno(.ENOTCAPABLE) }
            current = copy(root)
            return
        }
        switch descriptor {
        case .some(let given): current = given.share()
        case .none: current = caller.directories.object.current(&context)
        }
        if !cursor.isEmpty && !isDirectory(current) { throw .errno(.ENOTDIR) }
        if isStrict {
            start = copy(current)
            do throws(Errno) {
                switch start {
                case .some(let start): try visited.add(start)
                case .none: break
                }
            } catch {
                throw .errno(error)
            }
        }
    }

    /// Ends all uses. Nobody may use the walker after.
    mutating func end(_ context: inout Sleepable) {
        current.take()?.end(&context)
        start.take()?.end(&context)
        root.take()?.end(&context)
        jailRoot.take()?.end(&context)
        visited.end(&context)
    }

    private borrowing func copy(_ node: borrowing Use<Vnode>?) -> Use<Vnode>? {
        switch node {
        case .some(let node): return node.share()
        case .none: return nil
        }
    }

    private borrowing func isDirectory(_ node: borrowing Use<Vnode>?) -> Bool {
        switch node {
        case .some(let node): return node.object.kind == .directory
        case .none: return false
        }
    }

    private borrowing func matches(_ node: borrowing Use<Vnode>, _ other: borrowing Use<Vnode>?) -> Bool {
        switch other {
        case .some(let other): return isSame(node, other)
        case .none: return false
        }
    }

    mutating func run(_ wanted: Wanted, _ context: inout Sleepable) throws(Refusal) -> Walked {
        let walked = try steps(wanted, &context)
        // What is refused from now on is not the walk's.
        asked = nil
        return walked
    }

    private mutating func steps(_ wanted: Wanted, _ context: inout Sleepable) throws(Refusal) -> Walked {
        while true {
            var component: PathPart? = nil
            component = try refusing { () throws(Errno) in try cursor.next(path[0], into: &tree.names[0]) }
            guard let component else {
                // Only slashes: `/`, or a link to it. Or an empty path that means the start.
                if wanted != .file { throw .errno(.EISDIR) }
                guard let node = current.take() else { panic("a walk without a place") }
                return .file(node)
            }
            if !isDirectory(current) { throw .errno(.ENOTDIR) }
            switch current {
            case .some(let node): asked = node.object.mount.share()
            case .none: break
            }
            tree.firstHasSlash = component.hasSlash
            let isDot = tree.names[0].isItself || tree.names[0].isParent

            if component.isLast && wanted != .file {
                if isDot {
                    if wanted != .create { throw .errno(.EINVAL) }
                    return .dot(try step(&context))
                }
                // A link with a slash behind it is followed, also for a change.
                if component.hasSlash, let found = try peek(&context) {
                    if found.object.kind == .link {
                        try follow(consume found, &context)
                        continue
                    }
                    found.end(&context)
                }
                guard let directory = current.take() else { panic("a walk without a place") }
                return .name(in: directory)
            }

            isAtTop = false
            var next = try step(&context)
            if next.object.kind == .link
                && (!component.isLast || !options.contains(.noFollow) || component.hasSlash) {
                try follow(consume next, &context)
                continue
            }
            if next.object.kind == .directory && !isAtTop {
                next = try cross(consume next, &context)
            }
            if component.isLast {
                if (component.hasSlash || options.contains(.directory)) && next.object.kind != .directory {
                    next.end(&context)
                    throw .errno(.ENOTDIR)
                }
                return .file(next)
            }
            current.take()?.end(&context)
            current = consume next
        }
    }

    /// The last name, if it is there.
    @inline(never) private mutating func peek(_ context: inout Sleepable) throws(Refusal) -> Use<Vnode>? {
        switch current {
        case .some(let directory):
            do throws(Refusal) {
                return try tree.child(of: directory, .first, &context)
            } catch {
                if error != .errno(.ENOENT) { throw error }
                return nil
            }
        case .none: return nil
        }
    }

    /// Into the name that is in hand.
    private mutating func step(_ context: inout Sleepable) throws(Refusal) -> Use<Vnode> {
        if tree.names[0].isParent { return try up(&context) }
        switch current {
        case .some(let directory):
            if tree.names[0].isItself { return try tree.itself(directory, &context) }
            return try tree.child(of: directory, .first, &context)
        case .none: panic("a walk without a place")
        }
    }

    /// `..`: at a mount's root from the directory that it covers, and not above the roots of
    /// the process.
    @inline(never) private mutating func up(_ context: inout Sleepable) throws(Refusal) -> Use<Vnode> {
        while true {
            guard let node = current.take() else { panic("a walk without a place") }
            if isStrict && matches(node, start) {
                current = consume node
                throw .errno(.ENOTCAPABLE)
            }
            if matches(node, root) || matches(node, jailRoot) {
                current = node.share()
                if isStrict {
                    node.end(&context)
                    throw .errno(.ENOTCAPABLE)
                }
                isAtTop = true
                return node
            }
            if node.object.id == node.object.mount.object.rootId {
                let mount = node.object.mount.share()
                if let covered = coveredDirectory(of: mount, &context) {
                    node.end(&context)
                    asked = covered.object.mount.share()
                    current = consume covered
                    continue
                }
                // The root of all, or of a mount that was taken away by force.
                current = node.share()
                if node.object.withShared(&context, { locked, _ in locked.isDead }) {
                    node.end(&context)
                    throw .errno(.ENOTDIR)
                }
                isAtTop = true
                return node
            }
            var parent: Use<Vnode>
            do throws(Refusal) {
                parent = try tree.parent(of: node, isOurs: false, &context)
            } catch {
                current = consume node
                throw error
            }
            current = consume node
            // It may have been moved, and then its parent is nowhere that this walk was.
            if isStrict && !visited.contains(parent) {
                parent.end(&context)
                throw .errno(.ENOTCAPABLE)
            }
            return parent
        }
    }

    /// Into what is mounted on a directory, if anything is.
    @inline(never) private mutating func cross(_ node: consuming Use<Vnode>, _ context: inout Sleepable)
        throws(Refusal) -> Use<Vnode> {
        do throws(Errno) {
            if isStrict { try visited.add(node) }
        } catch {
            node.end(&context)
            throw .errno(error)
        }
        var root: Use<Vnode>? = nil
        do throws(Refusal) {
            root = try crossMounts(at: node, &context)
        } catch {
            node.end(&context)
            throw error
        }
        guard let mounted = root.take() else { return node }
        node.end(&context)
        do throws(Errno) {
            if isStrict { try visited.add(mounted) }
        } catch {
            mounted.end(&context)
            throw .errno(error)
        }
        return mounted
    }

    /// The text of a link goes in front of what is left. Its use ends here. `current` stays
    /// the link's directory, unless the text begins at the root.
    @inline(never) mutating func follow(_ link: consuming Use<Vnode>, _ context: inout Sleepable) throws(Refusal) {
        // `openOrCreate` comes here after a walk that had ended.
        asked = link.object.mount.share()
        do throws(Refusal) {
            try readText(link, &context)
        } catch {
            link.end(&context)
            throw error
        }
        link.end(&context)
        if cursor.isAbsolute(path[0]) {
            if isStrict { throw .errno(.ENOTCAPABLE) }
            current.take()?.end(&context)
            current = copy(root)
        }
    }

    private borrowing func readLink(_ link: borrowing Use<Vnode>, into buffer: inout PathBuffer, _ context: inout Sleepable)
        throws(Refusal) -> Int {
        var elements = buffer.mutableSpan
        var into = elements.mutableBytes
        return try link.object.withShared(&context) { (locked, context) throws(Refusal) in
            try locked.readLink(&into, &context)
        }
    }

    private mutating func readText(_ link: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Refusal) {
        links += 1
        if links > mostLinks { throw .errno(.ELOOP) }
        var text: Table<PathBuffer>
        if let kept = linkText.take() {
            text = kept
        } else {
            text = try refusing { () throws(Errno) in try Table(capacity: 1) }
            try refusing { () throws(Errno) in try text.append(PathBuffer(repeating: 0)) }
        }
        var count = 0
        do throws(Refusal) {
            count = try readLink(link, into: &text[0], &context)
            try refusing { () throws(Errno) in
                try cursor.prepend(text[0].span.bytes.extracting(0..<count), into: &path[0])
            }
        } catch {
            linkText = consume text
            throw error
        }
        linkText = consume text
    }
}

// MARK: Trying again

/// A call that a signal or the end of its thread waits for does not begin again.
private func lookAtSignals(_ context: inout Sleepable) throws(Failure) {
    if !hasProgram() || ownAttention().rawValue & EndsFor.signals.bits == 0 { return }
    if case .interrupted(let restart) = lookAtAttention(&context) { throw .interrupted(restart: restart) }
}

/// Runs `body` until it does not ask to be tried again. What it asks to have done first, it
/// does itself, since it knows the mount.
func retrying<R: ~Copyable>(
    _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
) throws(Failure) -> R {
    var times = 0
    while true {
        do throws(Refusal) {
            return try body(&context)
        } catch {
            if case .errno(let errno) = error { throw .errno(errno) }
        }
        try lookAtSignals(&context)
        times += 1
        if times == 100 { log("vfs: a call is not done after 100 tries") }
    }
}

extension Mount {
    /// For `lookAgain` from a step outside the write section: its work is done inside, and
    /// the wait for memory with nothing held.
    borrowing func prepareRetry(_ refusal: Refusal, _ context: inout Sleepable) {
        guard case .lookAgain(let first) = refusal, let work = first else { return }
        if case .memory = work { return beforeRetry(work, &context) }
        do throws(Refusal) {
            try withWriteSection(&context) { (context) throws(Refusal) in beforeRetry(work, &context) }
        } catch {
            // The thread ends.
        }
    }

    /// A change: in the write section, with what `lookAgain` asks for done before it is left.
    borrowing func changing<R: ~Copyable>(
        _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try withWriteSection(&context) { (context) throws(Refusal) -> R in
            do throws(Refusal) {
                return try body(&context)
            } catch {
                if case .lookAgain(let work) = error { beforeRetry(work, &context) }
                throw error
            }
        }
    }
}

/// One try of a call with a path: the walk, and then `body` with where it came to. The
/// walker's uses end here.
func withWalk<R: ~Copyable>(
    _ descriptor: borrowing Use<Vnode>?, _ text: RawSpan, _ options: WalkOptions, _ caller: borrowing FileCaller,
    _ wanted: Wanted, _ context: inout Sleepable,
    _ body: (inout Walker, consuming Walked, inout Sleepable) throws(Refusal) -> R
) throws(Refusal) -> R {
    var walker = try makeWalker(text, options, caller.credential.share())
    do throws(Refusal) {
        try walker.begin(descriptor, caller, &context)
        let walked = try walker.run(wanted, &context)
        let result = try body(&walker, walked, &context)
        walker.end(&context)
        return result
    } catch {
        // What the walk itself was told: `body` does its own.
        switch walker.asked {
        case .some(let mount): mount.object.prepareRetry(error, &context)
        case .none: break
        }
        walker.end(&context)
        throw error
    }
}

/// The file that a path leads to, with a use and no lock. `descriptor` nil is `AT_FDCWD`.
public func walk(
    from descriptor: borrowing Use<Vnode>?, _ path: RawSpan, _ options: WalkOptions = .none,
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Use<Vnode> {
    try retrying(&context) { (context) throws(Refusal) in
        try withWalk(descriptor, path, options, caller, .file, &context) { (_, walked, context) throws(Refusal) in
            switch consume walked {
            case .file(let node): return node
            case .name(let node):
                node.end(&context)
                panic("a walk to a file ends in a name")
            case .dot(let node):
                node.end(&context)
                panic("a walk to a file ends in a name")
            }
        }
    }
}
