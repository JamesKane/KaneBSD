// SPDX-License-Identifier: BSD-2-Clause
// Models of a vnode's life and of mounts (docs/lld/vnode-layer.md, Tests): the kernel's
// steps of services/vfs over `ModelMount`, with the kernel's sleep lock and wait.
//
// Each thread is bound to a CPU of its own, which has an idle thread. The models of three
// threads that sleep are searched within two preemptions.
//
// A planted bug is another step in the place of the kernel's, marked CHANGED, or a thread that
// goes another way than the kernel. Where nothing is planted, all steps are the kernel's.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing
@testable import Vfs

private struct Scene {
    let rig: Rig
    let mount: ModelMount

    init(_ model: Model, _ presets: [Preset], plant: VnodePlant = .nothing) {
        rig = Rig(model)
        rig.world.allAreBound = true
        mount = ModelMount(rig, presets, plant: plant)
    }

    func run(_ bodies: [(String, () -> Void)], _ wrong: @escaping () -> String?) {
        var threads: [ThreadRef] = []
        for (number, body) in bodies.enumerated() {
            threads.append(rig.thread(body.0, bound: number, runsOn: number, body.1))
        }
        for number in bodies.indices { _ = rig.idle(number) }
        for thread in threads { rig.cpu(first: thread) }
        let mount = mount
        rig.finish { tableIsWrong(mount) ?? wrong() }
    }
}

/// What must be so when every thread has ended: nothing is half done.
private func tableIsWrong(_ mount: ModelMount) -> String? {
    for (n, record) in mount.records.enumerated() {
        let stage = Stage(rawValue: UInt8(record.stage.value))!
        if record.isListed.value == 0 {
            if record.node.value != 0 { return "vnode \(n) has a node and is in no table" }
            continue
        }
        if stage != .cached && stage != .active { return "vnode \(n) is left \(stage)" }
        if record.node.value == 0 { return "vnode \(n) is in the table without a node" }
        if stage == .cached && record.isDue.value != 0 { return "vnode \(n) is cached and still to be written" }
    }
    if mount.writes.value.first.value != 0 || mount.writes.value.second.value != 0 { return "the write section is left" }
    return nil
}

/// A use of the number, which has a node as long as nobody kills.
private func findAndEnd(_ mount: ModelMount, _ paths: Paths) {
    guard let use = mount.vnode(7) else { return mount.model.expect(false, "not found") }
    mount.lock(use.n)
    mount.model.expect(mount.records[use.n].node.load() != 0, "a use of a vnode without a node")
    mount.unlock(use.n)
    paths.took(use.n == 0 ? "found the old one" : "made a new one")
    mount.end(use)
}

// MARK: Two that look for one number, and one that reclaims it

private func twoAndAReclaim(_ paths: Paths, plant: VnodePlant = .nothing) -> (Model) -> Void {
    { model in
        let scene = Scene(model, [Preset(id: 7)], plant: plant)
        let mount = scene.mount
        scene.run([
            ("first", { findAndEnd(mount, paths) }),
            ("second", { findAndEnd(mount, paths) }),
            ("reclaimer", {
                var context = Sleepable()
                if mount.reclaimCached(ModelVnode(n: 0), &context) { paths.took("reclaimed") }
            }),
        ]) { nil }
    }
}

// MARK: The last use against a new one, against `kill`

private func lastUse(_ paths: Paths, plant: VnodePlant = .nothing, isDue: Bool) -> (Model) -> Void {
    { model in
        let scene = Scene(model, [Preset(id: 7, stage: .active, uses: 1, isDue: isDue)], plant: plant)
        let mount = scene.mount
        scene.run([
            ("last", {
                mount.end(ModelUse(n: 0))
                paths.took("gave the last back")
            }),
            ("new", {
                guard let use = mount.vnode(7) else { return model.expect(false, "not found") }
                paths.took(use.n == 0 ? "a new use of the old one" : "made a new one")
                if isDue { mount.dirty(use) }
                mount.end(use)
            }),
            ("killer", {
                var context = Sleepable()
                mount.kill(ModelVnode(n: 0), &context)
                model.expect(mount.records[0].node.load() == 0, "a killed vnode has its node")
                paths.took("killed")
            }),
        ]) { nil }
    }
}

// MARK: Suspend against a writer whose last use writes, and a `kill`

private enum Killer {
    case kernel
    /// PLANTED: it takes the vnode's lock first, and then waits for the second class.
    case lockedFirst
}

private func suspend(_ paths: Paths, plant: VnodePlant = .nothing, killer: Killer = .kernel) -> (Model) -> Void {
    { model in
        // The old file of the number has no name left, and `revoke` still has it.
        let scene = Scene(model, [Preset(id: 7, stage: .active, uses: 1, isDue: true, isRemoved: true, isCondemned: true)],
                          plant: plant)
        let mount = scene.mount
        scene.run([
            ("writer", {
                var new: ModelUse? = nil
                mount.change { _ in new = mount.makeFile(7) }
                guard let use = new else { return model.expect(false, "no new file") }
                mount.change { _ in mount.dirty(use) }
                mount.end(use)
                paths.took("wrote")
            }),
            ("suspender", {
                var context = Sleepable()
                mount.suspendWrites(&context)
                mount.isSuspendedByOther.store(1)
                model.expect(mount.writingNow.load() == 0, "something is written under a suspended mount")
                // As `synchroniseAll` does.
                mount.lock(0)
                mount.unlock(0)
                mount.isSuspendedByOther.store(0)
                mount.resumeWrites(&context)
                paths.took("suspended")
            }),
            ("killer", {
                var context = Sleepable()
                if killer == .kernel {
                    mount.kill(ModelVnode(n: 0), &context)
                } else {
                    // CHANGED: the lock, and then the wait for the class.
                    mount.lock(0)
                    mount.enterSecond(&context)
                    mount.leaveSecond(&context)
                    mount.unlock(0)
                    mount.kill(ModelVnode(n: 0), &context)
                }
                mount.end(ModelUse(n: 0))
                paths.took("killed")
            }),
        ]) {
            // What was put off is done by the ender, which has not run.
            if mount.records[0].node.value != 0 { return "the old vnode has its node" }
            return mount.disk[1].value == 0 && mount.names.value.records[1].putOffAt.value == 0
                ? "the new file was never written" : nil
        }
    }
}

// MARK: Unmount against a walk that crosses into it

private enum Walk {
    case kernel
    /// PLANTED: it asks for the root without entering the crossings.
    case noCrossing
}

private func unmount(_ paths: Paths, isForced: Bool, plant: VnodePlant = .nothing, walk: Walk = .kernel,
                     asker: Bool = false) -> (Model) -> Void {
    { model in
        let scene = Scene(model, [], plant: plant)
        let mount = scene.mount
        var bodies: [(String, () -> Void)] = [
            ("walker", {
                var context = Sleepable()
                if mount.isUncovered.load() != 0 { return paths.took("found nothing mounted") }
                if walk == .kernel && !mount.enterCrossing(&context) { return paths.took("the mount was gone") }
                let root = mount.vnode(1)
                // Behind the crossings, the mount lets the walk have its root.
                model.expect(root != nil, "a walk was refused the root")
                if walk == .kernel { mount.leaveCrossing(&context) }
                if let root {
                    paths.took("crossed")
                    mount.end(root)
                }
            }),
            ("unmounter", {
                var context = Sleepable()
                do throws(Errno) {
                    try mount.unmount(isForced: isForced, &context)
                    paths.took("unmounted")
                } catch {
                    model.expect(error == .EBUSY && !isForced, "another refusal")
                    paths.took("busy")
                }
            }),
        ]
        if asker {
            // As who has a directory of the mount, and asks for a child.
            bodies.append(("asker", {
                if let child = mount.vnode(8) {
                    paths.took("asked and got")
                    mount.end(child)
                } else {
                    paths.took("asked and was refused")
                }
            }))
        }
        scene.run(bodies) {
            if mount.isUnmounted.value != 0, mount.records.contains(where: { $0.isListed.value != 0 }) {
                return "a vnode is left after the unmount"
            }
            return nil
        }
    }
}

@Suite(.serialized) struct VnodeModels {
    @Test func twoLookAndOneReclaims() {
        let paths = Paths()
        verify("vnode: two look for one number, one reclaims", nil, preemptions: 2, twoAndAReclaim(paths))
        #expect(paths.taken == ["found the old one", "made a new one", "reclaimed"], "\(paths.taken)")
        verify("vnode: two look, one reclaims, PLANTED stage outside the lock", .race, preemptions: 2,
               twoAndAReclaim(Paths(), plant: .claimOutsideLock))
        verify("vnode: two look, one reclaims, PLANTED a waiter does not begin again", .assertion, preemptions: 2,
               twoAndAReclaim(Paths(), plant: .noSecondLook))
    }

    @Test func theLastUse() {
        for isDue in [false, true] {
            let paths = Paths()
            verify("vnode: the last use, a new one and a kill\(isDue ? ", written" : "")", nil, preemptions: 2,
                   lastUse(paths, isDue: isDue))
            #expect(paths.taken == ["gave the last back", "a new use of the old one", "made a new one", "killed"],
                    "\(paths.taken)")
        }
        verify("vnode: the last use, PLANTED count and stage in two steps", .assertion, preemptions: 2,
               lastUse(Paths(), plant: .countThenStage, isDue: false))
    }

    @Test func suspendAgainstAWriter() {
        let paths = Paths()
        verify("vnode: suspend, a writer and a kill", nil, preemptions: 2, suspend(paths))
        #expect(paths.taken == ["wrote", "suspended", "killed"], "\(paths.taken)")
        verify("vnode: suspend, PLANTED one class", .deadlock, preemptions: 2, suspend(Paths(), plant: .oneClass))
        verify("vnode: suspend, PLANTED waits for the class with a vnode locked", .deadlock, preemptions: 2,
               suspend(Paths(), killer: .lockedFirst))
    }

    @Test func unmountAgainstAWalk() {
        for isForced in [false, true] {
            let paths = Paths()
            verify("vnode: unmount\(isForced ? " by force" : "") against a walk", nil, preemptions: 2,
                   unmount(paths, isForced: isForced))
            #expect(paths.taken.isSuperset(of: ["crossed", "unmounted", "the mount was gone"]), "\(paths.taken)")
        }
        let paths = Paths()
        verify("vnode: unmount by force against a walk and one who asks", nil, preemptions: 2,
               unmount(paths, isForced: true, asker: true))
        #expect(paths.taken.isSuperset(of: ["asked and got", "asked and was refused"]), "\(paths.taken)")
        verify("vnode: unmount, PLANTED no crossings", .assertion, preemptions: 2,
               unmount(Paths(), isForced: true, walk: .noCrossing))
        verify("vnode: unmount, PLANTED the table left open", .assertion, preemptions: 2,
               unmount(Paths(), isForced: true, plant: .tableLeftOpen, asker: true))
    }
}
