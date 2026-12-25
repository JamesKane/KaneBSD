// SPDX-License-Identifier: BSD-2-Clause
// The state machine of a vnode's life, one step after another: each test is one thread, and
// so one execution.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing
@testable import Vfs

private func alone(_ presets: [Preset], _ body: @escaping (ModelMount) -> Void) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        rig.world.allAreBound = true
        let mount = ModelMount(rig, presets)
        let thread = rig.thread("alone", bound: 0, runsOn: 0) { body(mount) }
        _ = rig.idle(0)
        rig.cpu(first: thread)
        rig.finish { nil }
    }
}

private func stage(_ mount: ModelMount, _ n: Int) -> Stage { Stage(rawValue: UInt8(mount.records[n].stage.value))! }

@Suite struct VnodeStateTests {
    @Test func stagesAndCounts() {
        verify("vnode states: find, cache, reclaim, make again", nil, alone([]) { mount in
            var context = Sleepable()
            let model = mount.model
            let one = mount.vnode(7)!
            let two = mount.vnode(7)!
            model.expect(one.n == two.n && mount.records[one.n].uses.value == 2, "not one vnode with two uses")
            model.expect(!mount.reclaimCached(ModelVnode(n: one.n), &context), "reclaimed while used")
            mount.end(one)
            model.expect(stage(mount, two.n) == .active, "not active")
            mount.end(two)
            model.expect(stage(mount, two.n) == .cached, "not cached")
            model.expect(mount.reclaimCached(ModelVnode(n: two.n), &context), "not reclaimed")
            model.expect(stage(mount, two.n) == .dead && mount.records[two.n].isListed.value == 0, "not dead")
            let three = mount.vnode(7)!
            model.expect(three.n != two.n, "a dead vnode was found")
        })
    }

    @Test func lastUseAndPuttingOff() {
        verify("vnode states: a lastUse, and one put off", nil,
               alone([Preset(id: 7, stage: .active, uses: 1, isDue: true)]) { mount in
            var context = Sleepable()
            let model = mount.model
            mount.change { context in
                mount.end(ModelUse(n: 0))
                model.expect(mount.names.value.putOffCount == 1 && mount.disk[0].value == 0, "not put off")
            }
            model.expect(mount.records[0].uses.value == 1 && stage(mount, 0) == .active, "a use that does not count")
            mount.endPutOff(.ender, &context)
            model.expect(mount.disk[0].value == 1 && stage(mount, 0) == .cached, "not written and cached")
        })
    }

    @Test func removedFiles() {
        verify("vnode states: reclaim at the last use", nil,
               alone([Preset(id: 7, stage: .active, uses: 1, isDue: true, isRemoved: true)]) { mount in
            mount.end(ModelUse(n: 0))
            mount.model.expect(stage(mount, 0) == .dead && mount.records[0].node.value == 0, "not gone")
        })
        verify("vnode states: make over a condemned one", nil,
               alone([Preset(id: 7, stage: .active, uses: 1, isDue: true, isRemoved: true, isCondemned: true)]) { mount in
            let new = mount.makeFile(7)!
            mount.model.expect(new.n == 1 && stage(mount, 0) == .dead, "the old one lives")
            mount.end(ModelUse(n: 0))
            mount.model.expect(mount.records[0].uses.value == 0, "the dead one's use is left")
        })
        verify("vnode states: two vnodes for one number", .assertion,
               alone([Preset(id: 7, stage: .active, uses: 1)]) { mount in _ = mount.makeFile(7) })
    }

    @Test func unmounting() {
        verify("vnode states: unmount, busy and by force", nil, alone([Preset(id: 7, stage: .active, uses: 1)]) { mount in
            var context = Sleepable()
            let model = mount.model
            do throws(Errno) {
                try mount.unmount(isForced: false, &context)
                model.expect(false, "unmounted with a use")
            } catch {
                model.expect(error == .EBUSY, "not EBUSY")
            }
            let again = mount.vnode(7)!
            mount.end(again)
            do throws(Errno) { try mount.unmount(isForced: true, &context) } catch { model.expect(false, "not by force") }
            model.expect(mount.isUnmounted.value == 1 && stage(mount, 0) == .dead, "not gone")
            model.expect(mount.vnode(7) == nil && !mount.enterCrossing(&context), "a vnode after the unmount")
            mount.change { _ in }
            mount.end(ModelUse(n: 0))
        })
    }
}
