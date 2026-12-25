// SPDX-License-Identifier: BSD-2-Clause
// Small models of address spaces (docs/lld/address-spaces.md, Tests): the kernel's
// `UserRoot`, `ShootDown`, `clear`, `enter` and `removeAllMappings`, over `CheckedWorld`
// (CheckedSpaces.swift). The model of the whole fault is another's.
//
// Planted bugs are where the world forgets to do what the code asks.
import Arch
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Maps
import Testing

private func world(_ model: Model, cpus: Int) -> CheckedWorld {
    let world = CheckedWorld(model)
    world.remoteInvalidation = .interrupts
    world.makeSpaces(cpus: cpus)
    return world
}

private func handlers(_ world: CheckedWorld, _ cpus: Int) {
    for cpu in 0..<cpus { world.answerSpaces(onCPU: cpu) }
}

/// What `switchSpace` does: with interrupts masked.
private func switched(_ model: Model, _ body: () -> Void) {
    let were = model.disableInterrupts()
    body()
    model.restoreInterrupts(were)
}

// MARK: A switch against a shoot-down

/// CPU 1 goes to a space, from the kernel's root or from another space, and back to the
/// kernel's, while CPU 0 takes a page of that space away and frees its frame.
private func switchAgainstShootDown(_ remote: RemoteInvalidation, fromAnother: Bool) -> (Model) -> Void {
    { model in
        let world = CheckedWorld(model)
        world.remoteInvalidation = remote
        world.makeSpaces(cpus: 2)
        let space = world.addSpace(entries: [0: 0])
        world.addRecord(0, space, page: 0)
        let other = world.addSpace(entries: [1: 1], loadedOn: fromAnother ? [1] : [])
        world.addRecord(1, other, page: 1)
        model.thread("takes away") {
            var context = Sleepable()
            world.clear(space, PageSpan(first: 0, count: 1), &context)
            world.leaveFrame(0)
        }
        model.thread("switches") {
            switched(model) {
                if fromAnother {
                    world[space: space].user.take(1, from: world[space: other].user, world)
                } else {
                    world[space: space].user.enter(1, world)
                }
            }
            switched(model) { world[space: space].user.leave(1, world) }
        }
        handlers(world, 2)
        model.atEnd { [unowned world] in
            world.spacesAreWrong() ?? (world.peekFrameIsFree(0) ? nil : "the frame is not freed")
        }
    }
}

// MARK: removeMappings against an enter of the same frame, and an unmap

/// CPU 0 takes all mappings of a frame away, as the writer of a page that was seen from
/// below does. CPU 1 enters the same frame in another space, and then unmaps the page of
/// the first. CPU 2 has the first space loaded and only answers.
private func removeAgainstEnterAndUnmap(_ model: Model) {
    let world = world(model, cpus: 3)
    let one = world.addSpace(entries: [0: 0], loadedOn: [2])
    let two = world.addSpace()
    world.addRecord(0, one, page: 0)
    model.thread("removes") {
        var context = Sleepable()
        world.removeAllMappings(0, &context)
        model.expect(!world.isTranslated(one, page: 0, frame: 0), "a mapping that was there before is left")
    }
    model.thread("enters and unmaps") {
        var context = Sleepable()
        do throws(Errno) {
            _ = try world.enter(two, page: 0, frame: 0, .read, .normal, replacing: false, &context)
        } catch {
            world.abandon("no memory in a model")
        }
        world.clear(one, PageSpan(first: 0, count: 1), &context)
    }
    model.thread("has the space") {}
    handlers(world, 3)
    model.atEnd { [unowned world] in world.spacesAreWrong() }
}

/// The frame is taken out of its object, so nobody enters it: CPU 0 takes its mappings away
/// and lets go of it, while CPU 1 unmaps it.
private func takeOutAgainstUnmap(_ model: Model) {
    let world = world(model, cpus: 3)
    let one = world.addSpace(entries: [0: 0], loadedOn: [2])
    world.addRecord(0, one, page: 0)
    model.thread("takes out") {
        var context = Sleepable()
        world.removeAllMappings(0, &context)
        world.leaveFrame(0)
    }
    model.thread("unmaps") {
        var context = Sleepable()
        world.clear(one, PageSpan(first: 0, count: 1), &context)
    }
    model.thread("has the space") {}
    handlers(world, 3)
    model.atEnd { [unowned world] in
        world.spacesAreWrong() ?? (world.peekFrameIsFree(0) ? nil : "the frame is not freed")
    }
}

/// Two take all mappings of one frame away, as writers in two shadows of one backing do.
/// Each must leave none that a CPU remembers, also where the other was first.
private func twoRemovers(_ model: Model) {
    let world = world(model, cpus: 3)
    let one = world.addSpace(entries: [0: 0], loadedOn: [2])
    world.addRecord(0, one, page: 0)
    for name in ["first", "second"] {
        model.thread(name) {
            var context = Sleepable()
            world.removeAllMappings(0, &context)
            model.expect(!world.isTranslated(one, page: 0, frame: 0), "a CPU remembers a mapping that was removed")
        }
    }
    model.thread("has the space") {}
    handlers(world, 3)
    model.atEnd { [unowned world] in world.spacesAreWrong() }
}

/// CPU 0 removes the mappings of one frame while CPU 1, in the space, replaces what is at
/// the page with another: it must not be entered before the old translation is gone.
private func enterAfterRemove(_ model: Model) {
    let world = world(model, cpus: 3)
    let one = world.addSpace(entries: [0: 0], loadedOn: [2])
    world.addRecord(0, one, page: 0)
    model.thread("removes") {
        var context = Sleepable()
        world.removeAllMappings(0, &context)
    }
    model.thread("replaces") {
        var context = Sleepable()
        do throws(Errno) {
            _ = try world.enter(one, page: 0, frame: 1, .read, .normal, replacing: true, &context)
        } catch {
            world.abandon("no memory in a model")
        }
    }
    model.thread("has the space") {}
    handlers(world, 3)
    model.atEnd { [unowned world] in
        if world.peekEntry(one, 0) != .page(1, .read, .normal) { return "the new frame is not there" }
        return world.spacesAreWrong()
    }
}

/// A space ends and its owner drops it while another removes a mapping of one of its pages.
private func removeAgainstEnd(_ model: Model) {
    let world = world(model, cpus: 2)
    let one = world.addSpace(entries: [0: 0])
    world.addRecord(0, one, page: 0)
    model.thread("removes") {
        var context = Sleepable()
        world.removeAllMappings(0, &context)
    }
    model.thread("ends") {
        var context = Sleepable()
        world.end(one, &context)
        world.drop(one)
    }
    handlers(world, 2)
    model.atEnd { [unowned world] in world.spacesAreWrong() }
}

@Suite struct SpaceModels {
    @Test func aSwitchAgainstAShootDown() {
        for fromAnother in [false, true] {
            let name = "switch against shoot-down\(fromAnother ? ", from another" : "")"
            verify(name, nil, switchAgainstShootDown(.interrupts, fromAnother: fromAnother))
            verify(name, .assertion, plant: "the bit set after the root is loaded",
                   switchAgainstShootDown(.interrupts, fromAnother: fromAnother))
            verify(name, .assertion, plant: "the bit cleared before the root is loaded",
                   switchAgainstShootDown(.interrupts, fromAnother: fromAnother))
            verify(name, nil, switchAgainstShootDown(.direct, fromAnother: fromAnother))
        }
    }

    @Test func removeMappingsAgainstAnEnterAndAnUnmap() {
        verify("remove, enter, unmap", nil, removeAgainstEnterAndUnmap)
        verify("remove, enter, unmap", .assertion, plant: "no shoot-down of a space",
               removeAgainstEnterAndUnmap)
    }

    @Test func aFrameTakenOutAgainstAnUnmap() {
        verify("take out, unmap", nil, takeOutAgainstUnmap)
        verify("take out, unmap", .assertion, plant: "no holds", takeOutAgainstUnmap)
        verify("take out, unmap", .assertion, plant: "no shoot-down of a space", takeOutAgainstUnmap)
    }

    @Test func twoRemoversOfOneFrame() {
        verify("two removers", nil, twoRemovers)
        verify("two removers", .assertion, plant: "holds not looked at", twoRemovers)
    }

    @Test func anEnterAfterARemoval() {
        verify("enter after remove", nil, enterAfterRemove)
        verify("enter after remove", .assertion, plant: "pending not looked at", enterAfterRemove)
    }

    @Test func removeMappingsAgainstTheEndOfTheSpace() {
        verify("remove against end", nil, removeAgainstEnd)
        verify("remove against end", .assertion, plant: "no reference to the space", removeAgainstEnd)
    }
}
