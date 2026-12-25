// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The steps of a rename (docs/lld/vnode-layer.md, Along a path, Rename), in the write section.
// `.first` is the source's name, and `.second` the target's.
//
// Why there is no cycle of waits stands in the design. What makes it so is here: the
// directories in the order of the tree, under the mount's rename lock, and then the files.

/// The uses that a rename takes. The caller ends them, outside the write section.
struct RenameUses<Node: ~Copyable>: ~Copyable {
    var source: Node? = nil
    var target: Node? = nil
    /// The source, as it was looked at before anything was locked exclusively.
    var seen: Node? = nil
}

enum RenameOutcome: Equatable, Sendable {
    case done
    /// The names have changed meanwhile: walk again.
    case again
}

protocol RenameWorld: TreeWorld, ~Copyable {
    /// With all locked: what depends on the kinds of the two, which never change. `ENOTDIR`,
    /// `EISDIR`, `EEXIST`. Nil: there is no target.
    borrowing func checkKinds(isSourceDirectory: Bool, isTargetDirectory: Bool?) throws(Refusal)
    /// Whether the source may leave its directory, and go into another one if `moves`.
    borrowing func checkSource(
        _ directory: borrowing Locked, _ source: borrowing Locked, moves: Bool, _ context: inout Sleepable
    ) throws(Refusal)
    /// Whether the target may be replaced.
    borrowing func checkTarget(
        _ directory: borrowing Locked, _ target: borrowing Locked, _ context: inout Sleepable
    ) throws(Refusal)

    // The filesystem's `rename`: with one directory or two, and with a target or without.
    borrowing func rename(
        _ directory: inout Locked, _ source: inout Locked, _ places: inout Places, _ context: inout Sleepable
    ) throws(Refusal)
    borrowing func rename(
        _ directory: inout Locked, _ source: inout Locked, replacing target: inout Locked, _ places: inout Places,
        _ context: inout Sleepable
    ) throws(Refusal)
    borrowing func rename(
        from: inout Locked, to: inout Locked, _ source: inout Locked, _ places: inout Places,
        _ context: inout Sleepable
    ) throws(Refusal)
    borrowing func rename(
        from: inout Locked, to: inout Locked, _ source: inout Locked, replacing target: inout Locked,
        _ places: inout Places, _ context: inout Sleepable
    ) throws(Refusal)

    // Steps that a model may plant a bug in.

    /// Which of two different directories is locked first. `EINVAL` when the source is the
    /// target's directory or above it, `ENOTEMPTY` or `EISDIR` when the target is so for the
    /// source's. Under the rename lock, with no vnode locked.
    borrowing func isFromFirst(
        _ from: borrowing Node, _ to: borrowing Node, source: UInt64, target: UInt64?, isSourceDirectory: Bool,
        _ context: inout Sleepable
    ) throws(Refusal) -> Bool
}

/// What a way up met.
struct Ascent: Equatable {
    var depth = 0
    var sawFirst = false
    var sawSecond = false
}

extension RenameWorld where Self: ~Copyable {
    borrowing func isFromFirst(
        _ from: borrowing Node, _ to: borrowing Node, source: UInt64, target: UInt64?, isSourceDirectory: Bool,
        _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        try kernelIsFromFirst(from, to, source: source, target: target, isSourceDirectory: isSourceDirectory, &context)
    }

    /// From a directory to the root of its mount, one shared lock at a time, and whether two
    /// numbers were met, the directory's own among them. No directory changes its parent
    /// meanwhile.
    borrowing func ascend(
        from directory: borrowing Node, watching first: UInt64, _ second: UInt64?, _ context: inout Sleepable
    ) throws(Refusal) -> Ascent {
        var found = Ascent()
        let root = rootNumber(of: directory)
        var at: Node? = share(directory)
        while let node = at.take() {
            let id = number(of: node)
            if id == first { found.sawFirst = true }
            if id == second { found.sawSecond = true }
            if id == root {
                end(node, &context)
                break
            }
            at = try up(node, &context)
            found.depth += 1
        }
        return found
    }

    /// The parent in the place of a directory, whose use ends.
    private borrowing func up(_ node: consuming Node, _ context: inout Sleepable) throws(Refusal) -> Node {
        let next: Node
        do throws(Refusal) {
            next = try parent(of: node, isOurs: true, &context)
        } catch {
            end(node, &context)
            throw error
        }
        // Nothing above it, and it is not the root: it has been removed.
        if number(of: next) == number(of: node) {
            end(next, &context)
            end(node, &context)
            throw .errno(.ENOENT)
        }
        end(node, &context)
        return next
    }

    /// Of two directories of which neither is above the other: whether, where their two ways
    /// up meet, the child on the way of `from` has the lower number.
    borrowing func isLowerWay(
        _ from: borrowing Node, depth fromDepth: Int, _ to: borrowing Node, depth toDepth: Int,
        _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        var one: Node? = share(from), two: Node? = share(to)
        var oneDepth = fromDepth, twoDepth = toDepth
        var isLower = false
        var failure: Refusal? = nil
        do throws(Refusal) {
            while oneDepth > twoDepth {
                one = try up(one.take()!, &context)
                oneDepth -= 1
            }
            while twoDepth > oneDepth {
                two = try up(two.take()!, &context)
                twoDepth -= 1
            }
            while true {
                let a = one.take()!, b = two.take()!
                let aNumber = number(of: a), bNumber = number(of: b)
                one = try up(a, &context)
                two = try up(b, &context)
                var isMet = false
                switch one {
                case .some(let a):
                    switch two {
                    case .some(let b): isMet = number(of: a) == number(of: b)
                    case .none: break
                    }
                case .none: break
                }
                if isMet {
                    isLower = aNumber < bNumber
                    break
                }
                // Both have come to the root without meeting: the tree has changed under us.
                if oneDepth == 0 { throw .errno(.ENOENT) }
                oneDepth -= 1
            }
        } catch {
            failure = error
        }
        if let node = one.take() { end(node, &context) }
        if let node = two.take() { end(node, &context) }
        if let failure { throw failure }
        return isLower
    }

    @inline(never) borrowing func kernelIsFromFirst(
        _ from: borrowing Node, _ to: borrowing Node, source: UInt64, target: UInt64?, isSourceDirectory: Bool,
        _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        let above = try ascend(from: to, watching: source, number(of: from), &context)
        if above.sawFirst { throw .errno(.EINVAL) }
        let below = try ascend(from: from, watching: target ?? 0, number(of: to), &context)
        if target != nil && below.sawFirst { throw .errno(isSourceDirectory ? .ENOTEMPTY : .EISDIR) }
        // The one above first.
        if above.sawSecond { return true }
        if below.sawSecond { return false }
        return try isLowerWay(from, depth: below.depth, to, depth: above.depth, &context)
    }

    // MARK: The whole of it

    // The branches are functions of their own, not inlined: each has files locked in its
    // frame, and a frame with all of them in it is too much of a kernel's stack.

    /// Both names are in one directory: no parent changes, so no rename lock and no walk up.
    @inline(never) borrowing func renameWithin(
        _ directory: borrowing Node, _ places: inout Places, _ kept: inout RenameUses<Node>,
        _ context: inout Sleepable
    ) throws(Refusal) {
        try withExclusive(directory, &context) { (locked, context) throws(Refusal) in
            guard let source = try find(.first, for: .renameFrom, in: &locked, &places, &context) else {
                throw .errno(.ENOENT)
            }
            try mayChange(locked, &context)
            let target = try find(.second, for: .renameTo, in: &locked, &places, &context)
            try takeFiles(directory, source: source, target: target, &kept, &context)
            switch kept.source {
            case .some(let file):
                switch kept.target {
                case .some(let replaced):
                    if target == source {
                        try checkOnly(locked, file, &context)
                    } else {
                        try replace(&locked, file, replaced, &places, &context)
                    }
                case .none: try move(&locked, file, &places, &context)
                }
            case .none: break
            }
        }
    }

    /// Two names of one file: nothing happens, if it could have.
    @inline(never) private borrowing func checkOnly(
        _ directory: borrowing Locked, _ file: borrowing Node, _ context: inout Sleepable
    ) throws(Refusal) {
        try withExclusive(file, &context) { (file, context) throws(Refusal) in
            try checkSource(directory, file, moves: false, &context)
        }
    }

    @inline(never) private borrowing func replace(
        _ directory: inout Locked, _ file: borrowing Node, _ replaced: borrowing Node, _ places: inout Places,
        _ context: inout Sleepable
    ) throws(Refusal) {
        try withBoth(file, replaced, &context) { (file, replaced, context) throws(Refusal) in
            try checkSource(directory, file, moves: false, &context)
            try checkTarget(directory, replaced, &context)
            try rename(&directory, &file, replacing: &replaced, &places, &context)
        }
    }

    @inline(never) private borrowing func move(
        _ directory: inout Locked, _ file: borrowing Node, _ places: inout Places, _ context: inout Sleepable
    ) throws(Refusal) {
        try withExclusive(file, &context) { (file, context) throws(Refusal) in
            try checkSource(directory, file, moves: false, &context)
            try rename(&directory, &file, &places, &context)
        }
    }

    @inline(never) private borrowing func replace(
        from: inout Locked, to: inout Locked, _ file: borrowing Node, _ replaced: borrowing Node,
        _ places: inout Places, _ context: inout Sleepable
    ) throws(Refusal) {
        try withBoth(file, replaced, &context) { (file, replaced, context) throws(Refusal) in
            try checkSource(from, file, moves: true, &context)
            try checkTarget(to, replaced, &context)
            try rename(from: &from, to: &to, &file, replacing: &replaced, &places, &context)
        }
    }

    @inline(never) private borrowing func move(
        from: inout Locked, to: inout Locked, _ file: borrowing Node, _ places: inout Places,
        _ context: inout Sleepable
    ) throws(Refusal) {
        try withExclusive(file, &context) { (file, context) throws(Refusal) in
            try checkSource(from, file, moves: true, &context)
            try rename(from: &from, to: &to, &file, &places, &context)
        }
    }

    /// The vnodes of the two files, which are under what is locked, and the checks of their
    /// kinds, before either is locked. For two names of one file, `target` is another use.
    @inline(never) private borrowing func takeFiles(
        _ directory: borrowing Node, source: UInt64, target: UInt64?, _ kept: inout RenameUses<Node>,
        _ context: inout Sleepable
    ) throws(Refusal) {
        kept.source = try vnode(source, near: directory, &context)
        if let target { kept.target = try vnode(target, near: directory, &context) }
        var isSourceDirectory = false
        var isTargetDirectory: Bool? = nil
        switch kept.source {
        case .some(let node): isSourceDirectory = isDirectory(node)
        case .none: break
        }
        switch kept.target {
        case .some(let node): isTargetDirectory = isDirectory(node)
        case .none: break
        }
        try checkKinds(isSourceDirectory: isSourceDirectory, isTargetDirectory: isTargetDirectory)
    }

    /// Two files in the order of their kind: directories, which are siblings or lie in two
    /// directories that are locked in the tree's order, by number; others as all lock them.
    @inline(never) private borrowing func withBoth(
        _ first: borrowing Node, _ second: borrowing Node, _ context: inout Sleepable,
        _ body: (inout Locked, inout Locked, inout Sleepable) throws(Refusal) -> Void
    ) throws(Refusal) {
        if !isDirectory(first) { return try withFiles(first, second, &context, body) }
        if number(of: first) < number(of: second) {
            try withExclusive(first, &context) { (one, context) throws(Refusal) in
                try withExclusive(second, &context) { (two, context) throws(Refusal) in
                    try body(&one, &two, &context)
                }
            }
        } else {
            try withExclusive(second, &context) { (two, context) throws(Refusal) in
                try withExclusive(first, &context) { (one, context) throws(Refusal) in
                    try body(&one, &two, &context)
                }
            }
        }
    }

    /// The source's number. The file itself goes into `kept.seen`.
    @inline(never) private borrowing func lookAtSource(
        _ from: borrowing Node, _ kept: inout RenameUses<Node>, _ context: inout Sleepable
    ) throws(Refusal) -> UInt64 {
        var source: UInt64 = 0
        try withShared(from, &context) { (locked, context) throws(Refusal) in
            source = try lookup(.first, in: locked, isOurs: false, &context)
            try mayChange(locked, &context)
            kept.seen = try vnode(source, near: from, &context)
        }
        return source
    }

    /// The target's number, or nil if the name is free.
    @inline(never) private borrowing func lookAtTarget(
        _ to: borrowing Node, _ context: inout Sleepable
    ) throws(Refusal) -> UInt64? {
        var target: UInt64? = nil
        try withShared(to, &context) { (locked, context) throws(Refusal) in
            do throws(Refusal) {
                target = try lookup(.second, in: locked, isOurs: false, &context)
            } catch {
                if error != .errno(.ENOENT) { throw error }
            }
            try mayChange(locked, &context)
        }
        return target
    }

    /// Two different directories of one mount.
    @inline(never) borrowing func renameBetween(
        _ from: borrowing Node, _ to: borrowing Node, _ places: inout Places, _ kept: inout RenameUses<Node>,
        _ context: inout Sleepable
    ) throws(Refusal) -> RenameOutcome {
        try withRenames(of: from, &context) { (context) throws(Refusal) -> RenameOutcome in
            // What the names are now, under one shared lock at a time.
            let source = try lookAtSource(from, &kept, &context)
            var isSourceDirectory = false
            switch kept.seen {
            case .some(let node): isSourceDirectory = isDirectory(node)
            case .none: break
            }
            let target = try lookAtTarget(to, &context)
            if try isFromFirst(from, to, source: source, target: target, isSourceDirectory: isSourceDirectory, &context) {
                return try withExclusive(from, &context) { (one, context) throws(Refusal) -> RenameOutcome in
                    try withExclusive(to, &context) { (two, context) throws(Refusal) -> RenameOutcome in
                        try renameLocked(from, &one, &two, source: source, target: target, &places, &kept, &context)
                    }
                }
            }
            return try withExclusive(to, &context) { (two, context) throws(Refusal) -> RenameOutcome in
                try withExclusive(from, &context) { (one, context) throws(Refusal) -> RenameOutcome in
                    try renameLocked(from, &one, &two, source: source, target: target, &places, &kept, &context)
                }
            }
        }
    }

    /// Whether the names are still those of `source` and `target`. Finds their places.
    @inline(never) private borrowing func areAsSeen(
        _ from: inout Locked, _ to: inout Locked, source: UInt64, target: UInt64?,
        _ places: inout Places, _ context: inout Sleepable
    ) throws(Refusal) -> Bool {
        let now = try find(.first, for: .renameFrom, in: &from, &places, &context)
        let there = try find(.second, for: .renameTo, in: &to, &places, &context)
        if now != source || there != target { return false }
        try mayChange(from, &context)
        try mayChange(to, &context)
        return true
    }

    /// With both directories locked: the names must be what they were, and then the files.
    @inline(never) private borrowing func renameLocked(
        _ near: borrowing Node, _ from: inout Locked, _ to: inout Locked, source: UInt64, target: UInt64?,
        _ places: inout Places, _ kept: inout RenameUses<Node>, _ context: inout Sleepable
    ) throws(Refusal) -> RenameOutcome {
        if try !areAsSeen(&from, &to, source: source, target: target, &places, &context) { return .again }
        try takeFiles(near, source: source, target: target, &kept, &context)
        switch kept.source {
        case .some(let file):
            switch kept.target {
            case .some(let replaced):
                if target == source {
                    try checkOnly(from, file, &context)
                } else {
                    try replace(from: &from, to: &to, file, replaced, &places, &context)
                }
            case .none: try move(from: &from, to: &to, file, &places, &context)
            }
        case .none: break
        }
        return .done
    }
}
