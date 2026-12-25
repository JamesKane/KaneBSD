// SPDX-License-Identifier: BSD-2-Clause
// Small models of faults, `fork` and holding (docs/lld/address-spaces.md, Tests): the
// kernel's fault, `unmap`, `forkMap`, `takeOut` and `collapse`, over `CheckedWorld`
// (CheckedFaults.swift). Of the table of models these are the rows 1 to 6 and 8.
//
// Each thread is on a CPU of its own. A space is loaded on the CPUs that its threads run
// on. The planted bugs are steps that the world lets a model replace.
//
// Every search is within one or two preemptions: a fault alone is a hundred steps.
import Arch
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Maps
import Testing

/// Frames of the model's objects: those that are there from the start follow the twelve that
/// the threads take theirs from.
private let firstFrame = 12

private func world(_ model: Model, cpus: Int) -> CheckedWorld {
    let world = CheckedWorld(model)
    world.remoteInvalidation = .interrupts
    world.makeSpaces(cpus: cpus, frames: 18, records: 6)
    world.makeObjects()
    return world
}

private func handlers(_ world: CheckedWorld, _ cpus: Int) {
    for cpu in 0..<cpus { world.answerSpaces(onCPU: cpu) }
}

private let one = PageSpan(first: 0, count: 1)

private func read(_ space: CheckedSpace) {
    var context = Sleepable()
    do throws(FaultRefusal) {
        try space.fault(0, .read, holding: false, grows: false, &context)
    } catch {
        space.world.model.expect(error == .notMapped, "a read fault is refused: \(error)")
    }
}

private func write(_ space: CheckedSpace) {
    var context = Sleepable()
    do throws(FaultRefusal) {
        try space.fault(0, .write, holding: false, grows: false, &context)
    } catch {
        space.world.model.expect(false, "a write fault is refused: \(error)")
    }
}

/// The frame of page 0 as the chain of objects has it now, the first object first.
private func newest(_ world: CheckedWorld, _ chain: [ObjectRef]) -> UInt32? {
    for object in chain where !world.isEnded(object) {
        if case .resident(let frame, _) = world.peekSlot(object, 0).state { return frame }
    }
    return nil
}

/// Nil when the space maps page 0 to nothing, or to the page that its chain has.
private func stale(_ world: CheckedWorld, _ space: CheckedSpace, _ chain: [ObjectRef]) -> String? {
    guard case .page(let frame, _, _) = world.peekEntry(space.tables, 0) else { return nil }
    if frame == newest(world, chain) { return nil }
    return "space \(space.tables.rawValue) maps frame \(frame), which is not its page any more"
}

private func wrong(_ world: CheckedWorld) -> String? { world.spacesAreWrong() ?? world.objectsAreWrong() }

// MARK: A fault against `unmap`

/// CPU 0 faults a page in while CPU 1 takes the mapping away and the object ends.
private func faultAgainstUnmap(_ model: Model) {
    let world = world(model, cpus: 2)
    let object = world.addObject(.anonymous, pages: 1, uses: 1, resident: [0: 7], isSoleView: true)
    let space = CheckedSpace(world, world.addSpace(loadedOn: [0]))
    space.addArea(0, object)
    model.thread("faults") { read(space) }
    model.thread("unmaps") {
        var context = Sleepable()
        do throws(Errno) { try space.unmap(one, &context) } catch { world.abandon("unmap refused") }
    }
    handlers(world, 2)
    model.atEnd { [unowned world, unowned space] in
        if world.peekEntry(space.tables, 0) != .none { return "the page is mapped where nothing is" }
        if world.peekFrame(firstFrame) != .freed { return "the page is not freed" }
        return wrong(world)
    }
}

/// The same with a page that is mapped already, which CPU 0 has translated.
private func mappedAgainstUnmap(_ model: Model) {
    let world = world(model, cpus: 2)
    let object = world.addObject(.anonymous, pages: 1, uses: 1, resident: [0: 7], isSoleView: true)
    let space = CheckedSpace(world, world.addSpace(entries: [0: firstFrame], loadedOn: [0]))
    world.addRecord(firstFrame, space.tables, page: 0)
    space.addArea(0, object)
    model.thread("has the space") {}
    model.thread("unmaps") {
        var context = Sleepable()
        do throws(Errno) { try space.unmap(one, &context) } catch { world.abandon("unmap refused") }
    }
    handlers(world, 2)
    model.atEnd { [unowned world] in
        if world.peekFrame(firstFrame) != .freed { return "the page is not freed" }
        return wrong(world)
    }
}

// MARK: A reader and a write fault

/// Two threads of one space, whose page is mapped from the object behind: CPU 0 writes
/// it, CPU 1 reads it.
private func readerAgainstWriter(_ model: Model) {
    let world = world(model, cpus: 2)
    // Another, a child's, sees the object behind too.
    let back = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
    let top = world.addObject(.anonymous, pages: 1, uses: 1, backing: back, isSoleView: true)
    let space = CheckedSpace(world, world.addSpace(entries: [0: firstFrame], loadedOn: [0, 1]))
    world.addRecord(firstFrame, space.tables, page: 0)
    space.addArea(0, top)
    model.thread("writes") {
        write(space)
        model.expect(!world.isTranslated(space.tables, page: 0, frame: firstFrame), "the old page is still read")
    }
    model.thread("reads") { read(space) }
    handlers(world, 2)
    model.atEnd { [unowned world, unowned space] in
        guard case .page(let frame, _, _) = world.peekEntry(space.tables, 0), frame == newest(world, [top]) else {
            return "the written page is not mapped"
        }
        if world.peekContents(firstFrame) != 7 { return "the old page was written" }
        return wrong(world)
    }
}

// MARK: Two processes, one top object

/// Two spaces share an object whose page is still the one behind it. One writes, which puts
/// the page into the object; the other reads.
private func sharedWriteAgainstRead(mapped: Bool) -> (Model) -> Void {
    { model in
        let world = world(model, cpus: 2)
        let back = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
        let top = world.addObject(.anonymous, pages: 1, uses: 2, backing: back)
        let writer = CheckedSpace(world, world.addSpace(loadedOn: [0]))
        let reader = CheckedSpace(world, world.addSpace(entries: mapped ? [0: firstFrame] : [:], loadedOn: [1]))
        if mapped { world.addRecord(firstFrame, reader.tables, page: 0) }
        writer.addArea(0, top, isShared: true)
        reader.addArea(0, top, isShared: true)
        world.removedEarly = [0: UInt32(firstFrame)]
        model.thread("writes") { write(writer) }
        model.thread("reads") { read(reader) }
        handlers(world, 2)
        model.atEnd { [unowned world, unowned writer, unowned reader] in
            stale(world, writer, [top, back]) ?? stale(world, reader, [top, back]) ?? wrong(world)
        }
    }
}

// MARK: Three levels, the middle one shared and writable

/// Space A has a private object over a middle one that space B maps and writes. The page is
/// in the last.
private func threeLevels(_ model: Model) {
    let world = world(model, cpus: 2)
    let bottom = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
    let middle = world.addObject(.anonymous, pages: 1, uses: 2, backing: bottom)
    let top = world.addObject(.anonymous, pages: 1, uses: 1, backing: middle, isSoleView: true)
    let a = CheckedSpace(world, world.addSpace(loadedOn: [0]))
    let b = CheckedSpace(world, world.addSpace(loadedOn: [1]))
    a.addArea(0, top, .read)
    b.addArea(0, middle, isShared: true)
    model.thread("reads in A") { read(a) }
    model.thread("writes in B") { write(b) }
    handlers(world, 2)
    model.atEnd { [unowned world, unowned a, unowned b] in
        stale(world, a, [top, middle, bottom]) ?? stale(world, b, [middle, bottom]) ?? wrong(world)
    }
}

/// The same chain, while B unmaps the middle object and somebody collapses the top one.
private func walkAgainstEndOfTheMiddle(_ model: Model) {
    let world = world(model, cpus: 2)
    let bottom = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
    let middle = world.addObject(.anonymous, pages: 1, uses: 2, backing: bottom)
    let top = world.addObject(.anonymous, pages: 1, uses: 1, backing: middle, isSoleView: true)
    let a = CheckedSpace(world, world.addSpace(loadedOn: [0]))
    let b = CheckedSpace(world, world.addSpace(loadedOn: [1]))
    a.addArea(0, top, .read)
    b.addArea(0, middle, isShared: true)
    model.thread("reads in A") { read(a) }
    model.thread("unmaps in B") {
        var context = Sleepable()
        do throws(Errno) { try b.unmap(one, &context) } catch { world.abandon("unmap refused") }
        world.collapse(top, &context)
    }
    handlers(world, 2)
    model.atEnd { [unowned world, unowned a] in stale(world, a, [top, middle, bottom]) ?? wrong(world) }
}

// MARK: Two threads, one page from below

private func twoFromBelow(_ model: Model) {
    let world = world(model, cpus: 2)
    // Another, a child's, sees the object behind too: else it would be collapsed.
    let back = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
    let top = world.addObject(.anonymous, pages: 1, uses: 1, backing: back, isSoleView: true)
    let space = CheckedSpace(world, world.addSpace(loadedOn: [0, 1]))
    space.addArea(0, top)
    model.thread("reads") { read(space) }
    model.thread("writes") { write(space) }
    handlers(world, 2)
    model.atEnd { [unowned world, unowned space] in stale(world, space, [top, back]) ?? wrong(world) }
}

// MARK: Taking a page out against a hold

/// CPU 0 holds the page of a space, as for I/O, and writes it. CPU 1 takes the page out of
/// the object, as `MADV_FREE` and a truncation do.
private func holdAgainstTakeOut(_ model: Model) {
    let world = world(model, cpus: 2)
    let object = world.addObject(.anonymous, pages: 1, uses: 1, resident: [0: 7], isSoleView: true)
    let space = CheckedSpace(world, world.addSpace(loadedOn: [0]))
    space.addArea(0, object)
    model.thread("holds and writes") {
        var context = Sleepable()
        do throws(FaultRefusal) {
            let frame = try space.fault(0, .write, holding: true, grows: false, &context)
            world.write(frame, 9)
            world.releaseHeld(frame, written: true, &context)
        } catch {
            world.model.expect(false, "a hold is refused: \(error)")
        }
    }
    model.thread("takes out") {
        var context = Sleepable()
        world.takeOut(object, 0..<1, &context)
    }
    handlers(world, 2)
    model.atEnd { [unowned world] in wrong(world) }
}

/// Another process unmaps the page while it is taken out. After `takeOut` no CPU may have a
/// translation of it, whoever cleared the entry.
private func takeOutAgainstAnotherUnmap(_ model: Model) {
    let world = world(model, cpus: 3)
    let object = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
    let space = CheckedSpace(world, world.addSpace(entries: [0: firstFrame], loadedOn: [2]))
    world.addRecord(firstFrame, space.tables, page: 0)
    space.addArea(0, object, isShared: true)
    model.thread("takes out") {
        var context = Sleepable()
        world.takeOut(object, 0..<1, &context)
        model.expect(!world.isTranslated(space.tables, page: 0, frame: firstFrame), "a CPU still has the page")
    }
    model.thread("unmaps") {
        var context = Sleepable()
        do throws(Errno) { try space.unmap(one, &context) } catch { world.abandon("unmap refused") }
    }
    model.thread("has the space") {}
    handlers(world, 3)
    model.atEnd { [unowned world] in wrong(world) }
}

// MARK: `fork` against a write on another CPU

/// A thread on CPU 1 writes the page while CPU 0 forks. What the child reads does not change.
private func forkAgainstWrite(_ model: Model) {
    let world = world(model, cpus: 2)
    let object = world.addObject(.anonymous, pages: 1, uses: 1, resident: [0: 7], isSoleView: true)
    world.addSpareObject()
    let parent = CheckedSpace(world, world.addSpace(entries: [0: firstFrame], written: [0], loadedOn: [0, 1]))
    world.addRecord(firstFrame, parent.tables, page: 0)
    parent.addArea(0, object)
    let child = CheckedSpace(world, world.addSpace())
    model.thread("forks") {
        var context = Sleepable()
        do throws(Errno) {
            let map = try parent.forkMap(&context)
            child.take(map, &context)
        } catch {
            world.abandon("fork refused")
        }
        var seen: [UInt64] = []
        for _ in 0..<2 {
            do throws(FaultRefusal) {
                let frame = try child.fault(0, .read, holding: true, grows: false, &context)
                seen.append(world.contents(frame))
                world.releaseHeld(frame, written: false, &context)
            } catch {
                world.model.expect(false, "the child cannot read: \(error)")
                return
            }
        }
        model.expect(seen[0] == seen[1], "the child's memory has changed")
    }
    model.thread("writes") {
        // A store of the program: through the translation that it has, or after a fault.
        let were = model.disableInterrupts()
        let mayWrite = world.mayWrite(page: 0, frame: firstFrame)
        if mayWrite { world.write(UInt32(firstFrame), 9) }
        model.restoreInterrupts(were)
        if mayWrite { return }
        var context = Sleepable()
        do throws(FaultRefusal) {
            let frame = try parent.fault(0, .write, holding: true, grows: false, &context)
            world.write(frame, 9)
            world.releaseHeld(frame, written: true, &context)
        } catch {
            world.model.expect(false, "a write is refused: \(error)")
        }
    }
    handlers(world, 2)
    model.atEnd { [unowned world] in wrong(world) }
}

/// Three threads of the parent: one forks, one has a writable translation and stores, and
/// one faults to write, which copies the page. A store that the copy misses would be lost.
private func forkAgainstAStoreAndACopy(_ model: Model) {
    let world = world(model, cpus: 3)
    let object = world.addObject(.anonymous, pages: 1, uses: 1, resident: [0: 7], isSoleView: true)
    world.addSpareObject()
    let parent = CheckedSpace(world, world.addSpace(entries: [0: firstFrame], written: [0], loadedOn: [1]))
    world.addRecord(firstFrame, parent.tables, page: 0)
    parent.addArea(0, object)
    model.thread("forks") {
        var context = Sleepable()
        do throws(Errno) {
            var map = try parent.forkMap(&context)
            map.endAll(&context)
        } catch {
            world.abandon("fork refused")
        }
    }
    model.thread("stores") {
        let were = model.disableInterrupts()
        if world.mayWrite(page: 0, frame: firstFrame) { world.write(UInt32(firstFrame), 9) }
        model.restoreInterrupts(were)
    }
    model.thread("faults to write") { write(parent) }
    handlers(world, 3)
    model.atEnd { [unowned world] in wrong(world) }
}

/// The entry is inherited as shared: from the fork on, two see the object, and a write that
/// puts a page into it must take the old one from the child too.
private func sharedForkThenWrite(_ model: Model) {
    let world = world(model, cpus: 2)
    // Another, a child's, sees the object behind too: else it would be collapsed.
    let back = world.addObject(.anonymous, pages: 1, uses: 2, resident: [0: 7])
    let top = world.addObject(.anonymous, pages: 1, uses: 1, backing: back, isSoleView: true)
    let parent = CheckedSpace(world, world.addSpace(loadedOn: [0]))
    parent.addArea(0, top, inheritance: .share)
    let child = CheckedSpace(world, world.addSpace(loadedOn: [1]))
    let forked = model.atomic("forked", UInt64(0))
    model.thread("forks, then writes") {
        var context = Sleepable()
        do throws(Errno) {
            let map = try parent.forkMap(&context)
            child.take(map, &context)
        } catch {
            world.abandon("fork refused")
        }
        forked.store(1, ordering: .releasing)
        write(parent)
    }
    model.thread("reads in the child") {
        forked.wait(ordering: .acquiring) { $0 == 1 }
        read(child)
    }
    handlers(world, 2)
    model.atEnd { [unowned world, unowned child] in stale(world, child, [top, back]) ?? wrong(world) }
}

@Suite struct FaultModels {
    @Test func aFaultAgainstAnUnmap() {
        verify("fault against unmap", nil, preemptions: 2, faultAgainstUnmap)
        verify("fault against unmap", .assertion, plant: "the map given back before the walk", preemptions: 2,
               faultAgainstUnmap)
        verify("mapped page against unmap", nil, mappedAgainstUnmap)
        verify("mapped page against unmap", .assertion, plant: "no shoot-down of a space", mappedAgainstUnmap)
    }

    @Test func aReaderAgainstAWriteFault() {
        verify("reader and write fault", nil, preemptions: 2, readerAgainstWriter)
        verify("reader and write fault", .assertion, plant: "the new entry before the old is shot down",
               preemptions: 2, readerAgainstWriter)
    }

    @Test func twoProcessesOneTopObject() {
        for mapped in [false, true] {
            let name = "shared write against read\(mapped ? ", mapped" : "")"
            verify(name, nil, preemptions: 2, sharedWriteAgainstRead(mapped: mapped))
        }
        verify("shared write against read", .assertion, plant: "the old mappings are left", preemptions: 2,
               sharedWriteAgainstRead(mapped: true))
        verify("shared write against read", .assertion, plant: "removed before the claim", preemptions: 2,
               sharedWriteAgainstRead(mapped: false))
    }

    @Test func threeLevelsWithASharedMiddle() {
        verify("three levels", nil, preemptions: 2, threeLevels)
        verify("three levels", .assertion, plant: "no second look", preemptions: 2, threeLevels)
        verify("three levels", .assertion, plant: "the old mappings are left", preemptions: 2, threeLevels)
        verify("end of the middle", nil, preemptions: 2, walkAgainstEndOfTheMiddle)
        verify("end of the middle", .assertion, plant: "passed objects are not held", preemptions: 2,
               walkAgainstEndOfTheMiddle)
    }

    @Test func twoThreadsOnePageFromBelow() {
        verify("two from below", nil, preemptions: 2, twoFromBelow)
        verify("two from below", .assertion, plant: "the claim given up before the entry", preemptions: 2,
               twoFromBelow)
    }

    @Test func takingAPageOutAgainstAHold() {
        verify("hold against take out", nil, preemptions: 2, holdAgainstTakeOut)
        verify("hold against take out", .race, plant: "a fault takes no hold", preemptions: 2,
               holdAgainstTakeOut)
        verify("take out against an unmap", nil, preemptions: 2, takeOutAgainstAnotherUnmap)
        verify("take out against an unmap", .assertion, plant: "no holds", preemptions: 2,
               takeOutAgainstAnotherUnmap)
        verify("take out against an unmap", .assertion, plant: "holds not looked at", preemptions: 2,
               takeOutAgainstAnotherUnmap)
    }

    @Test func forkAgainstAWrite() {
        verify("fork against write", nil, preemptions: 2, forkAgainstWrite)
        for plant in ["no shoot-down at fork", "written in place though others have it"] {
            verify("fork against write", .race, plant: plant, preemptions: 2, forkAgainstWrite)
        }
        verify("fork against a store and a copy", nil, preemptions: 1, forkAgainstAStoreAndACopy)
        verify("fork against a store and a copy", .race, plant: "shot down after the map is given back",
               preemptions: 1, forkAgainstAStoreAndACopy)
        verify("shared fork then write", nil, preemptions: 2, sharedForkThenWrite)
        verify("shared fork then write", .assertion, plant: "fork leaves the sole view", preemptions: 2,
               sharedForkThenWrite)
    }
}
