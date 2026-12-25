// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

/// The vnodes of a rename, all locked exclusively. It lends them one or two at a time, since
/// the two directories may be one, and Swift allows no second way to a value that may change.
public struct RenameSet: ~Copyable, ~Escapable {
    public enum Role: Equatable, Sendable { case fromDirectory, toDirectory, source, target }

    private var nodes: HeldSet<Vnode>
    /// The first is the directory of the source, and the second the source.
    public let isOneDirectory: Bool
    public let hasTarget: Bool

    // Swift has no optional `inout`, so the layer adds the others.

    /// `others` says which are added: first the target's directory, and then the target.
    @_lifetime(&directory, &source)
    init(_ directory: inout LockedVnode, _ source: inout LockedVnode, isOneDirectory: Bool, hasTarget: Bool) {
        nodes = HeldSet(&directory)
        nodes.add(&source)
        self.isOneDirectory = isOneDirectory
        self.hasTarget = hasTarget
    }

    @_lifetime(self: copy self, &next)
    mutating func add(_ next: inout LockedVnode) { nodes.add(&next) }

    private func number(_ role: Role) -> Int {
        switch role {
        case .fromDirectory: return 0
        case .source: return 1
        case .toDirectory: return isOneDirectory ? 0 : 2
        case .target:
            precondition(hasTarget, "a rename has no target")
            return isOneDirectory ? 2 : 3
        }
    }

    public mutating func with<F: FileSystem, R: ~Copyable, E: Error>(
        _: F.Type, _ role: Role, _ body: (inout Locked<F>) throws(E) -> R
    ) throws(E) -> R {
        try nodes.with(number(role)) { (locked) throws(E) -> R in try locked.withChange(F.self, body) }
    }

    /// Two different ones: `isOneDirectory` says whether the directories are.
    public mutating func with<F: FileSystem, R: ~Copyable, E: Error>(
        _: F.Type, _ first: Role, _ second: Role, _ body: (inout Locked<F>, inout Locked<F>) throws(E) -> R
    ) throws(E) -> R {
        try nodes.with(number(first), number(second)) { (first, second) throws(E) -> R in
            try first.withChange(F.self) { (first) throws(E) -> R in
                try second.withChange(F.self) { (second) throws(E) -> R in try body(&first, &second) }
            }
        }
    }

    /// For the layer: the places were found in the two directories, under these holds.
    mutating func rename(
        _ from: Name, at source: consuming Place, _ to: Name, at target: consuming Place, _ context: inout Sleepable
    ) throws(Refusal) {
        precondition(nodes.count == 2 + (isOneDirectory ? 0 : 1) + (hasTarget ? 1 : 0), "a rename without all its vnodes")
        nodes.with(number(.fromDirectory)) { directory in source.check(directory: directory.identity, hold: directory.hold) }
        nodes.with(number(.toDirectory)) { directory in target.check(directory: directory.identity, hold: directory.hold) }
        var from = NameAndPlace(from, source), to = NameAndPlace(to, target)
        for index in 1..<nodes.count {
            try nodes.with(0, index) { (first, other) throws(Refusal) in _ = try first.functions(with: other) }
        }
        let functions = try nodes.with(0) { (first) throws(Refusal) in first.vnode.mount.object.type.object.functions }
        try functions.rename(&self, &from, &to, &context)
    }
}
