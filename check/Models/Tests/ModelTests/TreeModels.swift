// SPDX-License-Identifier: BSD-2-Clause
// Models of walking and renaming (docs/lld/vnode-layer.md, Tests): the kernel's steps of
// services/vfs over `ModelTree`.
//
// A planted bug is another step in the place of the kernel's, marked CHANGED in TreeWorld.swift.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing
@testable import Vfs

private struct Scene {
    let rig: Rig
    let state: ModelTreeState
    let mount: ModelMount?

    /// `presets`: vnodes that die, if the model has any.
    init(_ model: Model, _ files: [ModelFile], presets: [Preset]? = nil) {
        rig = Rig(model)
        rig.world.allAreBound = true
        var dying: ModelMount? = nil
        if let presets { dying = ModelMount(rig, presets, poolSize: 4) }
        mount = dying
        state = ModelTreeState(rig, files, mount: dying)
    }

    func run(_ bodies: [(String, () -> Void)]) {
        var threads: [ThreadRef] = []
        for (number, body) in bodies.enumerated() {
            threads.append(rig.thread(body.0, bound: number, runsOn: number, body.1))
        }
        for number in bodies.indices { _ = rig.idle(number) }
        for thread in threads { rig.cpu(first: thread) }
        let state = state
        rig.finish { state.isWrong() }
    }
}

/// A wait in a circle of sleep locks, which the kernel's lock finds itself.
private func expectCircle(_ name: String, _ plant: String, _ model: (Model) -> Void) {
    let report = verify(name, .assertion, plant: nil, preemptions: 2, model)
    #expect("\(report)".contains("a chain of waits closes"), "\(plant): \(report)")
}

private let a = 0, b = 1, c = 2

/// `rename`, as `renameIn` does it: again when the names have changed meanwhile.
private func rename(_ tree: ModelTree, _ from: ModelNode, _ to: ModelNode, _ paths: Paths) {
    var context = Sleepable()
    for _ in 0..<3 {
        var kept = RenameUses<ModelNode>()
        var places: Void = ()
        var outcome = RenameOutcome.done
        do throws(Refusal) {
            if from.id == to.id {
                try tree.renameWithin(from, &places, &kept, &context)
            } else {
                outcome = try tree.renameBetween(from, to, &places, &kept, &context)
            }
        } catch {
            if case .errno(let errno) = error { paths.took("\(errno.rawValue)") }
            return
        }
        if outcome == .done { return paths.took("renamed") }
        paths.took("again")
    }
    tree.state.world.abandon("a rename that is never done")
}

private func remove(_ tree: ModelTree, _ kind: RemoveKind, _ directory: ModelNode, _ paths: Paths) {
    var context = Sleepable()
    var places: Void = ()
    var kept: ModelNode? = nil
    do throws(Refusal) {
        try tree.removeName(kind, from: directory, &places, &kept, &context)
        paths.took("removed")
    } catch {
        paths.took("not removed")
    }
    if let kept { tree.end(kept, &context) }
}

// MARK: A rename between directories, one within, and a removal

/// `others`: the rename within, the removal, or both.
private func links(_ paths: Paths, within: Bool = true, remover: Bool = true) -> (Model) -> Void {
    { model in
        // The root has directories 2 and 3, and the file 4 has a name in each.
        let scene = Scene(model, [
            ModelFile(parent: 1, entries: [2, 3, 0]), ModelFile(parent: 1, entries: [4, 0, 0]),
            ModelFile(parent: 1, entries: [4, 0, 0]), ModelFile(parent: 0, isDirectory: false),
        ])
        let state = scene.state
        var bodies: [(String, () -> Void)] = [
            ("between", {
                let tree = ModelTree(state: state, first: a, second: b)
                rename(tree, tree.node(2), tree.node(3), paths)
            }),
        ]
        if within {
            bodies.append(("within", {
                let tree = ModelTree(state: state, first: a, second: c)
                rename(tree, tree.node(3), tree.node(3), paths)
            }))
        }
        if remover {
            bodies.append(("remover", {
                let tree = ModelTree(state: state, first: a)
                remove(tree, .file, tree.node(2), paths)
            }))
        }
        scene.run(bodies)
    }
}

// MARK: Two directories that would go into each other

private func crossing(_ paths: Paths, plant: TreePlant = .nothing) -> (Model) -> Void {
    { model in
        let scene = Scene(model, [ModelFile(parent: 1, entries: [2, 3, 0]), ModelFile(parent: 1), ModelFile(parent: 1)])
        let state = scene.state
        scene.run([
            ("one", {
                let tree = ModelTree(state: state, first: a, second: c, plant: plant)
                rename(tree, tree.node(1), tree.node(3), paths)
            }),
            ("other", {
                let tree = ModelTree(state: state, first: b, second: c, plant: plant)
                rename(tree, tree.node(1), tree.node(2), paths)
            }),
        ])
    }
}

// MARK: The order of the two directories, against a removal

private func order(_ paths: Paths, plant: TreePlant = .nothing) -> (Model) -> Void {
    { model in
        // 2 is in 3, which is in the root, and has a file.
        let scene = Scene(model, [
            ModelFile(parent: 1, entries: [3, 0, 0]), ModelFile(parent: 3),
            ModelFile(parent: 1, entries: [4, 2, 0]), ModelFile(parent: 0, isDirectory: false),
        ])
        let state = scene.state
        scene.run([
            ("renamer", {
                let tree = ModelTree(state: state, first: a, second: a, plant: plant)
                rename(tree, tree.node(3), tree.node(2), paths)
            }),
            ("remover", {
                let tree = ModelTree(state: state, first: b)
                remove(tree, .directory, tree.node(3), paths)
            }),
        ])
    }
}

// MARK: A target that is above the source

private func above(_ paths: Paths, plant: TreePlant = .nothing) -> (Model) -> Void {
    { model in
        // 4 is in 3, which is in 2, which is in the root. 4 is to take 2's place.
        let scene = Scene(model, [
            ModelFile(parent: 1, entries: [2, 0, 0]), ModelFile(parent: 1, entries: [0, 3, 0]),
            ModelFile(parent: 2, entries: [0, 0, 4]), ModelFile(parent: 3),
        ])
        let state = scene.state
        scene.run([
            ("renamer", {
                let tree = ModelTree(state: state, first: c, second: a, plant: plant)
                rename(tree, tree.node(3), tree.node(1), paths)
            }),
            ("remover", {
                let tree = ModelTree(state: state, first: b)
                remove(tree, .directory, tree.node(2), paths)
            }),
        ])
    }
}

// MARK: `kill` of a directory against `..`, `.` and a removal in it

/// Directory 1 is at vnode 0, and its child 2 at vnode 1.
private func dying(_ paths: Paths, plant: TreePlant = .nothing, walker: Walker) -> (Model) -> Void {
    { model in
        let scene = Scene(model, [ModelFile(parent: 1, entries: [2, 0, 0]), ModelFile(parent: 1)], presets: [
            Preset(id: 1, stage: .active, uses: 2), Preset(id: 2, stage: walker == .up ? .active : .cached,
                                                           uses: walker == .up ? 1 : 0),
        ])
        let state = scene.state, mount = scene.mount!
        var bodies: [(String, () -> Void)] = [
            ("walker", {
                var context = Sleepable()
                let tree = ModelTree(state: state, plant: plant)
                let from = walker == .up ? tree.node(2, 1) : tree.node(1, 0)
                do throws(Refusal) {
                    let found = walker == .up
                        ? try tree.parent(of: from, isOurs: false, &context) : try tree.itself(from, &context)
                    model.expect(found.id == 1, "another directory")
                    paths.took("walked")
                    tree.end(found, &context)
                } catch {
                    paths.took("did not walk")
                }
                if walker == .up { tree.end(from, &context) }
            }),
            ("killer", {
                var context = Sleepable()
                mount.kill(ModelVnode(n: 0), &context)
                paths.took("killed")
                mount.end(ModelUse(n: 0))
            }),
        ]
        if walker == .up {
            bodies.append(("remover", {
                let tree = ModelTree(state: state, first: a)
                remove(tree, .directory, tree.node(1, 0), paths)
            }))
        }
        scene.run(bodies)
    }
}

private enum Walker { case up, here }

@Suite(.serialized) struct TreeModels {
    @Test func renamesAndARemoval() {
        let paths = Paths()
        // Two at a time within two preemptions, and all three within one: more are too many.
        verify("tree: a rename between directories against one within", nil, preemptions: 2,
               links(paths, remover: false))
        verify("tree: a rename between directories against a removal", nil, preemptions: 2,
               links(paths, within: false))
        verify("tree: a rename between directories, one within, a removal", nil, preemptions: 1, links(paths))
        #expect(paths.taken.contains("renamed") && paths.taken.contains("removed"), "\(paths.taken)")
    }

    @Test func twoThatCross() {
        let paths = Paths()
        verify("tree: two directories that would go into each other", nil, preemptions: 2, crossing(paths))
        #expect(paths.taken.contains("renamed") && paths.taken.contains("\(Errno.EINVAL.rawValue)"), "\(paths.taken)")
        verify("tree: crossing renames, PLANTED no rename lock", .assertion, preemptions: 2,
               crossing(Paths(), plant: .noRenameLock))
    }

    @Test func theOrderOfTwoDirectories() {
        let paths = Paths()
        verify("tree: a rename into a child against a removal", nil, preemptions: 2, order(paths))
        #expect(paths.taken.contains("renamed"), "\(paths.taken)")
        expectCircle("tree: rename and removal, PLANTED by their own numbers", "by number",
                     order(Paths(), plant: .byNumber))
    }

    @Test func aTargetAbove() {
        let paths = Paths()
        verify("tree: a rename over what is above against a removal", nil, preemptions: 2, above(paths))
        #expect(paths.taken.contains("\(Errno.ENOTEMPTY.rawValue)"), "\(paths.taken)")
        expectCircle("tree: over what is above, PLANTED walked from one side", "one side",
                     above(Paths(), plant: .oneSide))
    }

    @Test func aDyingDirectory() {
        let paths = Paths()
        verify("tree: kill against .. and a removal", nil, preemptions: 2, dying(paths, walker: .up))
        #expect(paths.taken.isSuperset(of: ["walked", "removed", "not removed", "killed"]), "\(paths.taken)")
        verify("tree: kill against .., PLANTED asked for with the child locked", .deadlock, preemptions: 2,
               dying(Paths(), plant: .parentLocked, walker: .up))
        verify("tree: kill against .", nil, preemptions: 2, dying(Paths(), walker: .here))
        verify("tree: kill against ., PLANTED itself by number", .deadlock, preemptions: 2,
               dying(Paths(), plant: .itselfByNumber, walker: .here))
    }
}
