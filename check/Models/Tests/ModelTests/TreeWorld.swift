// SPDX-License-Identifier: BSD-2-Clause
//
// A tree of directories in the checker's world, for the kernel's steps of a walk, a removal
// and a rename (services/vfs/Tree.swift and TreeRename.swift). Its names are plain words, so
// that who reads one without the directory's lock races. Every lock is exclusive: the kernel
// holds no two shared ones at once.
//
// Where a model needs vnodes that die, their lives and locks are `ModelMount`'s, which runs
// the kernel's `LifeWorld`. Elsewhere there is one lock per file.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
@testable import Vfs

/// The names that a directory may have: a, b and c.
let nameCount = 3

/// A file as the model begins: its number is its place in the list, from 1. The first is the
/// root.
struct ModelFile {
    var parent: Int
    var isDirectory = true
    /// By name: the number of the file, or 0.
    var entries: [Int] = [0, 0, 0]
}

private final class FileRecord {
    let isDirectory: Bool
    let parent, isRemoved: Plain<UInt64>
    let entries: [Plain<UInt64>]
    init(_ model: Model, _ number: Int, _ file: ModelFile) {
        isDirectory = file.isDirectory
        parent = model.plain("parent of \(number)", UInt64(file.parent))
        isRemoved = model.plain("\(number) removed")
        entries = (0..<nameCount).map { model.plain("\(number) name \($0)", UInt64(file.entries[$0])) }
    }
}

/// A sleep lock of the kernel, for who holds it exclusively.
private final class ModelLock {
    let word: SleepLockWord<CheckedWorld>
    init(_ world: CheckedWorld) { word = SleepLockWord(world, spins: 0) }
}

/// What all threads of a model have.
final class ModelTreeState {
    let model: Model
    let world: CheckedWorld
    /// Nil: no vnode dies.
    let mount: ModelMount?
    fileprivate let files: [FileRecord]
    private let words: [ModelLock]
    private let renames: ModelLock?

    init(_ rig: Rig, _ files: [ModelFile], mount: ModelMount? = nil) {
        let model = rig.model, world = rig.world
        self.model = model
        self.world = world
        self.mount = mount
        self.files = files.enumerated().map { FileRecord(model, $0.offset + 1, $0.element) }
        var words: [ModelLock] = []
        if mount == nil {
            for n in 0..<files.count {
                words.append(ModelLock(world))
                world.names(sleepLock: n, Self.number(n))
            }
            renames = ModelLock(world)
            world.names(sleepLock: files.count, Self.number(files.count))
        } else {
            renames = nil
        }
        self.words = words
    }

    private static func number(_ n: Int) -> UInt64 { UInt64(n + 1) * 64 }

    fileprivate func lock(_ n: Int) {
        if let mount { return mount.lock(n) }
        var context = Sleepable()
        // The kernel panics for a chain of waits that closes: the model fails first.
        words[n].word.take(world, Self.number(n), &context) { [world] _, _, _ in
            world.abandon("a chain of waits closes")
        }
    }
    fileprivate func unlock(_ n: Int) {
        if let mount { return mount.unlock(n) }
        var context = Sleepable()
        words[n].word.release(world, Self.number(n), &context)
    }
    fileprivate func lockRenames() {
        var context = Sleepable()
        renames!.word.take(world, Self.number(files.count), &context) { [world] _, _, _ in
            world.abandon("a chain of waits closes")
        }
    }
    fileprivate func unlockRenames() {
        var context = Sleepable()
        renames!.word.release(world, Self.number(files.count), &context)
    }

    /// Without the locks, when every thread has ended: a tree, with each directory in it once.
    func isWrong() -> String? {
        var names = [Int](repeating: 0, count: files.count)
        for (at, directory) in files.enumerated() {
            for entry in directory.entries where entry.value != 0 {
                let number = Int(entry.value)
                names[number - 1] += 1
                if directory.isRemoved.value != 0 { return "a removed directory has a name in it" }
                if files[number - 1].isRemoved.value != 0 { return "a name of a removed directory" }
                if files[number - 1].isDirectory && Int(files[number - 1].parent.value) != at + 1 {
                    return "directory \(number) has another parent than the one that names it"
                }
            }
        }
        for (at, file) in files.enumerated() where file.isDirectory && file.isRemoved.value == 0 {
            if names[at] != (at == 0 ? 0 : 1) { return "directory \(at + 1) has \(names[at]) names" }
            var above = at + 1
            var steps = 0
            while above != 1 && steps <= files.count {
                above = Int(files[above - 1].parent.value)
                steps += 1
            }
            if above != 1 { return "directory \(at + 1) is in a loop" }
        }
        return nil
    }
}

/// A use of a file: its number, and its lock or vnode.
struct ModelNode {
    let id: Int
    let n: Int
}

/// What is locked.
struct ModelLocked: ~Copyable, ~Escapable {
    let id: Int
    /// The vnode has died.
    let isDead: Bool
    @_lifetime(immortal) init(_ id: Int, isDead: Bool) {
        self.id = id
        self.isDead = isDead
    }
}

/// What is planted in a step.
enum TreePlant {
    case nothing
    /// PLANTED: no lock for renames between directories.
    case noRenameLock
    /// PLANTED: the directories are locked by their own numbers.
    case byNumber
    /// PLANTED: the way up is walked from the target's side only.
    case oneSide
    /// PLANTED: `..` asks for the parent with the child locked.
    case parentLocked
    /// PLANTED: `.` asks for itself by number with itself locked.
    case itselfByNumber
}

/// One thread's view: the names that its operation has in hand.
struct ModelTree: RenameWorld {
    typealias Node = ModelNode
    typealias Locked = ModelLocked
    typealias Places = Void

    unowned let state: ModelTreeState
    var first = 0
    var second = 0
    var plant = TreePlant.nothing

    var model: Model { state.model }
    /// The use that a thread begins with: of a vnode that is preset, or of the file.
    func node(_ id: Int, _ n: Int? = nil) -> ModelNode { ModelNode(id: id, n: n ?? id - 1) }

    func number(of node: borrowing ModelNode) -> UInt64 { UInt64(node.id) }
    func isDirectory(_ node: borrowing ModelNode) -> Bool { state.files[node.id - 1].isDirectory }
    func rootNumber(of node: borrowing ModelNode) -> UInt64 { 1 }
    func share(_ node: borrowing ModelNode) -> ModelNode {
        if let mount = state.mount { _ = mount.records[node.n].uses.wrappingAdd(1, ordering: .relaxed) }
        return copy node
    }
    func end(_ node: consuming ModelNode, _ context: inout Sleepable) {
        state.mount?.end(ModelUse(n: node.n))
    }
    func vnode(_ id: UInt64, near: borrowing ModelNode, _ context: inout Sleepable) throws(Refusal) -> ModelNode {
        guard let mount = state.mount else { return ModelNode(id: Int(id), n: Int(id) - 1) }
        guard let use = mount.vnode(id) else { throw .errno(.ENOENT) }
        return ModelNode(id: Int(id), n: use.n)
    }

    private func locked<R: ~Copyable>(
        _ node: ModelNode, _ context: inout Sleepable,
        _ body: (inout ModelLocked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        state.lock(node.n)
        let isDead = state.mount.map { $0.records[node.n].node.load() == 0 } ?? false
        var held = ModelLocked(node.id, isDead: isDead)
        do throws(Refusal) {
            let result = try body(&held, &context)
            state.unlock(node.n)
            return result
        } catch {
            state.unlock(node.n)
            throw error
        }
    }
    func withShared<R: ~Copyable>(
        _ node: borrowing ModelNode, _ context: inout Sleepable,
        _ body: (borrowing ModelLocked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try locked(copy node, &context) { (held, context) throws(Refusal) in try body(held, &context) }
    }
    func withExclusive<R: ~Copyable>(
        _ node: borrowing ModelNode, _ context: inout Sleepable,
        _ body: (inout ModelLocked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        try locked(copy node, &context, body)
    }
    func withFiles<R: ~Copyable>(
        _ first: borrowing ModelNode, _ second: borrowing ModelNode, _ context: inout Sleepable,
        _ body: (inout ModelLocked, inout ModelLocked, inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        let other = copy second
        let (low, high) = first.n < other.n ? (copy first, other) : (other, copy first)
        state.lock(low.n)
        state.lock(high.n)
        var one = ModelLocked(first.id, isDead: false), two = ModelLocked(second.id, isDead: false)
        do throws(Refusal) {
            let result = try body(&one, &two, &context)
            state.unlock(high.n)
            state.unlock(low.n)
            return result
        } catch {
            state.unlock(high.n)
            state.unlock(low.n)
            throw error
        }
    }
    func withRenames<R: ~Copyable>(
        of node: borrowing ModelNode, _ context: inout Sleepable, _ body: (inout Sleepable) throws(Refusal) -> R
    ) throws(Refusal) -> R {
        // CHANGED: nothing is taken.
        if plant == .noRenameLock { return try body(&context) }
        state.lockRenames()
        do throws(Refusal) {
            let result = try body(&context)
            state.unlockRenames()
            return result
        } catch {
            state.unlockRenames()
            throw error
        }
    }

    // MARK: Names

    private func record(_ directory: borrowing ModelLocked) throws(Refusal) -> FileRecord {
        if directory.isDead { throw .errno(.ENOTDIR) }
        let record = state.files[directory.id - 1]
        if record.isRemoved.load() != 0 { throw .errno(.ENOENT) }
        return record
    }
    private func name(_ slot: NameSlot) -> Int { slot == .second ? second : first }

    func search(_ directory: borrowing ModelLocked, _ context: inout Sleepable) throws(Refusal) {}
    func lookup(_ slot: NameSlot, in directory: borrowing ModelLocked, isOurs: Bool, _ context: inout Sleepable)
        throws(Refusal) -> UInt64 {
        let record = try record(directory)
        if slot == .parent { return record.parent.load() }
        let found = record.entries[name(slot)].load()
        if found == 0 { throw .errno(.ENOENT) }
        return found
    }
    func find(_ slot: NameSlot, for purpose: Purpose, in directory: inout ModelLocked, _ places: inout Void,
              _ context: inout Sleepable) throws(Refusal) -> UInt64? {
        let found = try record(directory).entries[name(slot)].load()
        return found == 0 ? nil : found
    }
    func mayChange(_ directory: borrowing ModelLocked, _ context: inout Sleepable) throws(Refusal) {}
    func settle(_ directory: inout ModelLocked, _ context: inout Sleepable) {}

    // MARK: Changes

    func mayRemove(_ kind: RemoveKind, _ directory: borrowing ModelLocked, _ file: borrowing ModelLocked,
                   _ context: inout Sleepable) throws(Refusal) {
        if (kind == .directory) != state.files[file.id - 1].isDirectory { throw .errno(.EPERM) }
    }
    private func checkEmpty(_ directory: borrowing ModelLocked) throws(Refusal) {
        for entry in state.files[directory.id - 1].entries where entry.load() != 0 { throw .errno(.ENOTEMPTY) }
    }
    func remove(_ kind: RemoveKind, _ directory: inout ModelLocked, _ file: inout ModelLocked, _ places: inout Void,
                _ context: inout Sleepable) throws(Refusal) {
        if kind == .directory {
            try checkEmpty(file)
            state.files[file.id - 1].isRemoved.store(1)
        }
        model.expect(state.files[directory.id - 1].entries[first].load() == UInt64(file.id), "another file at the name")
        state.files[directory.id - 1].entries[first].store(0)
    }

    func checkKinds(isSourceDirectory: Bool, isTargetDirectory: Bool?) throws(Refusal) {
        if let isTargetDirectory, isTargetDirectory != isSourceDirectory { throw .errno(.EISDIR) }
    }
    func checkSource(_ directory: borrowing ModelLocked, _ source: borrowing ModelLocked, moves: Bool,
                     _ context: inout Sleepable) throws(Refusal) {}
    func checkTarget(_ directory: borrowing ModelLocked, _ target: borrowing ModelLocked,
                     _ context: inout Sleepable) throws(Refusal) {}

    /// The names change, as in a filesystem.
    private func move(_ from: Int, _ to: Int, _ source: Int, replacing: Int?) throws(Refusal) {
        if let replacing, state.files[replacing - 1].isDirectory {
            for entry in state.files[replacing - 1].entries where entry.load() != 0 { throw .errno(.ENOTEMPTY) }
            state.files[replacing - 1].isRemoved.store(1)
        }
        // As a filesystem would feel a place that no longer holds what was looked up.
        model.expect(state.files[from - 1].entries[first].load() == UInt64(source), "the source is not at its name")
        model.expect(state.files[to - 1].entries[second].load() == UInt64(replacing ?? 0), "another target than was locked")
        state.files[to - 1].entries[second].store(UInt64(source))
        state.files[from - 1].entries[first].store(0)
        if state.files[source - 1].isDirectory { state.files[source - 1].parent.store(UInt64(to)) }
    }
    func rename(_ directory: inout ModelLocked, _ source: inout ModelLocked, _ places: inout Void,
                _ context: inout Sleepable) throws(Refusal) {
        try move(directory.id, directory.id, source.id, replacing: nil)
    }
    func rename(_ directory: inout ModelLocked, _ source: inout ModelLocked, replacing target: inout ModelLocked,
                _ places: inout Void, _ context: inout Sleepable) throws(Refusal) {
        try move(directory.id, directory.id, source.id, replacing: target.id)
    }
    func rename(from: inout ModelLocked, to: inout ModelLocked, _ source: inout ModelLocked, _ places: inout Void,
                _ context: inout Sleepable) throws(Refusal) {
        try move(from.id, to.id, source.id, replacing: nil)
    }
    func rename(from: inout ModelLocked, to: inout ModelLocked, _ source: inout ModelLocked,
                replacing target: inout ModelLocked, _ places: inout Void, _ context: inout Sleepable)
        throws(Refusal) {
        try move(from.id, to.id, source.id, replacing: target.id)
    }

    // MARK: Steps with a planted bug, and the kernel's own when none is planted

    func isFromFirst(_ from: borrowing ModelNode, _ to: borrowing ModelNode, source: UInt64, target: UInt64?,
                     isSourceDirectory: Bool, _ context: inout Sleepable) throws(Refusal) -> Bool {
        switch plant {
        case .byNumber:
            // CHANGED: no walk up.
            return from.id < to.id
        case .oneSide:
            // CHANGED: what is above `from` is not looked for.
            let above = try ascend(from: to, watching: source, number(of: from), &context)
            if above.sawFirst { throw .errno(.EINVAL) }
            return above.sawSecond
        default:
            return try kernelIsFromFirst(from, to, source: source, target: target,
                                         isSourceDirectory: isSourceDirectory, &context)
        }
    }

    func itself(_ directory: borrowing ModelNode, _ context: inout Sleepable) throws(Refusal) -> ModelNode {
        if plant != .itselfByNumber { return try kernelItself(directory, &context) }
        // CHANGED: asked for by number, with itself locked.
        let node = copy directory
        return try withShared(node, &context) { (locked, context) throws(Refusal) in
            try vnode(UInt64(locked.id), near: node, &context)
        }
    }

    func parent(of directory: borrowing ModelNode, isOurs: Bool, _ context: inout Sleepable)
        throws(Refusal) -> ModelNode {
        if plant != .parentLocked { return try kernelParent(of: directory, isOurs: isOurs, &context) }
        // CHANGED: the child stays locked.
        let child = copy directory
        return try withShared(child, &context) { (locked, context) throws(Refusal) in
            let id = try lookup(.parent, in: locked, isOurs: isOurs, &context)
            return try vnode(id, near: child, &context)
        }
    }
}
