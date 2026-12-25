// SPDX-License-Identifier: BSD-2-Clause
// Small models of memory objects (docs/lld/address-spaces.md, Tests): the kernel's
// `PageWalk`, `takeOut`, `resize` and `collapse`, over `CheckedWorld`, with the kernel's
// wait. The model of the whole fault is another's.
//
// Each thread is bound to a CPU of its own, which has an idle thread, as in LockModels.swift.
// Objects, pages and uses are there from the start. Those of collapse, where nobody waits, are
// searched whole, the others within one or two preemptions: with three threads that sleep
// and are woken, two are already millions of states.
//
// A planted bug is a copy of the kernel's step with one thing changed, marked CHANGED.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private struct Scene {
    let rig: Rig
    let paths: Paths
    var world: CheckedWorld { rig.world }

    init(_ model: Model, _ paths: Paths) {
        rig = Rig(model)
        self.paths = paths
        rig.world.allAreBound = true
        rig.world.makeObjects()
    }

    /// Each body on a CPU of its own, which has an idle thread. `wrong` judges the end.
    func run(_ bodies: [(String, () -> Void)], _ wrong: @escaping () -> String?) {
        var threads: [ThreadRef] = []
        for (number, body) in bodies.enumerated() {
            threads.append(rig.thread(body.0, bound: number, runsOn: number, body.1))
        }
        for number in bodies.indices { _ = rig.idle(number) }
        for thread in threads { rig.cpu(first: thread) }
        let world = rig.world
        rig.finish { [unowned world] in world.objectsAreWrong() ?? wrong() }
    }
}

/// A read of one page of `top`, as a fault does it: whoever finds it missing makes it, with
/// `made` in it, and whoever finds it busy waits and begins again. Nil when refused.
private func read(_ world: CheckedWorld, _ paths: Paths, _ top: ObjectRef, _ page: UInt64, made: UInt64) -> UInt64? {
    var context = Sleepable()
    while true {
        var walk = PageWalk(world, world.another(top), page: page)
        var look: PageLook
        do throws(Errno) {
            repeat { look = try walk.look(&context) } while look == .claimed || look == .down
        } catch {
            world.abandon("no memory in a model")
            return nil
        }
        switch look {
        case .resident:
            if let frame = walk.frameBelow {
                paths.took("read below")
                world.model.expect(walk.isStillEmptyAbove(&context), "a page appeared above the one that was read")
                return world.contents(frame)
            }
            paths.took("read in the first")
            return world.contents(walk.frame!)
        case .zero, .file:
            guard let frame = try? world.takeFrame() else {
                world.abandon("no frame in a model")
                return nil
            }
            world.write(frame, made)
            if !walk.put(frame, &context) {
                paths.took("put refused")
                world.freeFrame(frame)
                return nil
            }
            paths.took("made it")
            return world.contents(walk.frame ?? walk.frameBelow!)
        case .busy:
            paths.took("found it busy")
            let wait = walk.giveUpToWait()
            wait.wait(&context)
        case .refused:
            paths.took("refused")
            return nil
        case .claimed, .down:
            return nil
        }
    }
}

private func takeOut(_ world: CheckedWorld, _ paths: Paths, _ object: ObjectRef, _ pages: Range<UInt64>) {
    var context = Sleepable()
    let me = world.currentThread(), woken = world.timesWoken(me)
    world.takeOut(object, pages, &context)
    if world.timesWoken(me) != woken { paths.took("the taker waited") }
}

// MARK: A claim, a reader and a taker-out of one page

private enum Reader {
    case kernel
    /// PLANTED: a reader of a page that leaves is let in.
    case letIn
    /// PLANTED: the last reader of a page that leaves wakes nobody.
    case silentEnd
}

private enum Claimer {
    case kernel
    /// PLANTED: the claim ends and nobody is woken.
    case silent
}

/// A copy of a read of a resident page of an object, with a step changed.
private func plantedRead(_ world: CheckedWorld, _ object: ObjectRef, _ how: Reader, made: UInt64) {
    var context = Sleepable()
    var frame: UInt32 = 0
    let isIn: Bool = world[object].withLock(&context) { state, spinning in
        switch state.slot(0).state {
        case .resident:
            frame = state.change(0, &spinning) { $0.read() }
            return true
        case .leaving(let leaving, _) where how == .letIn:
            // CHANGED: it does not wait.
            frame = leaving
            state.slots.set(0, PageSlot(rawValue: state.slot(0).rawValue + 4))
            return true
        default: return false
        }
    }
    if !isIn { return }
    world.model.expect(world.contents(frame) == made, "a reader finds the page changed")
    world[object].withLock(&context) { state, spinning in
        if how == .silentEnd {
            // CHANGED: the slot is written, and nobody is woken.
            var slot = state.slot(0)
            _ = slot.endRead()
            state.slots.set(0, slot)
        } else {
            _ = state.change(0, &spinning) { $0.endRead() }
        }
    }
}

/// A copy of the claim and the filling of a page, with no wake-up.
private func silentClaim(_ world: CheckedWorld, _ object: ObjectRef, made: UInt64) {
    var context = Sleepable()
    let isMine: Bool = world[object].withLock(&context) { state, spinning in
        if state.slot(0) != .empty { return false }
        do throws(Errno) { try state.claim(0, &spinning) } catch { return false }
        return true
    }
    if !isMine { return }
    guard let frame = try? world.takeFrame() else { return }
    world.write(frame, made)
    world[object].withLock(&context) { state, _ in
        var slot = state.slot(0)
        slot.fill(frame)
        _ = slot.endRead()
        // CHANGED: the slot is written, and nobody is woken.
        state.slots.set(0, slot)
        world.enter(frame, object, page: 0)
    }
}

private func onePage(
    _ paths: Paths, isResident: Bool, reader: Reader = .kernel, claimer: Claimer = .kernel
) -> (Model) -> Void {
    { model in
        let scene = Scene(model, paths)
        let world = scene.world
        let object = world.addObject(.anonymous, pages: 1, uses: 3, resident: isResident ? [0: 7] : [:])
        let first: () -> Void = {
            if claimer == .silent { return silentClaim(world, object, made: 7) }
            let found = read(world, paths, object, 0, made: 7)
            model.expect(found == 7, "not the page's contents")
        }
        let second: () -> Void = {
            if reader != .kernel { return plantedRead(world, object, reader, made: 7) }
            let found = read(world, paths, object, 0, made: 7)
            model.expect(found == 7, "not the page's contents")
        }
        scene.run([("first", first), ("second", second), ("taker", { takeOut(world, paths, object, 0..<1) })]) { nil }
    }
}

// MARK: Collapse against a walk down the chain

private enum Collapser {
    case kernel
    /// PLANTED: the count of uses is looked at under the back's lock only.
    case oneLock
    /// PLANTED: a page is taken out of the back, and put into the front under another hold
    /// of the locks.
    case apart
}

private enum Walker {
    case kernel
    /// PLANTED: the use of the backing is taken after the front's lock is released.
    case lateUse
}

/// The front and the back are locked. `body` is what a collapse does there.
private func locked(
    _ world: CheckedWorld, _ front: ObjectRef, _ back: ObjectRef,
    _ body: (inout ObjectState<CheckedWorld>, inout ObjectState<CheckedWorld>, inout Spinning) -> Void
) {
    var context = Sleepable()
    world[front].withLock(&context) { state, spinning in
        world[back].withLock(&spinning) { behind, spinning in body(&state, &behind, &spinning) }
    }
}

private func plantedCollapse(_ world: CheckedWorld, _ front: ObjectRef, _ back: ObjectRef, _ how: Collapser) {
    var context = Sleepable()
    var removed: CheckedUse? = nil
    if how == .oneLock {
        // CHANGED: the count, under one lock.
        let isAlone = world[back].withLock(&context) { _, spinning in world.hasOneUse(back, &spinning) }
        if !isAlone { return }
        locked(world, front, back) { state, behind, spinning in
            if state.backingObject != back { return }
            var at: UInt64 = 0
            while let page = behind.nextPage(from: at, before: .max) {
                // Before `move`, whose precondition would end the process.
                guard case .resident(_, 0) = behind.slot(page).state else {
                    world.abandon("a collapse finds a reader in the object behind")
                    return
                }
                at = page + 1
            }
            world.movePages(&state, front, &behind, &spinning)
            removed = world.splice(&state, &behind)
        }
    } else {
        var taken = PageSlot.empty
        locked(world, front, back) { state, behind, spinning in
            if state.backingObject != back || !world.hasOneUse(back, &spinning) { return }
            // CHANGED: page 1, which is the back's alone, out of the back.
            if case .resident(_, 0) = behind.slot(1).state {
                taken = behind.slot(1)
                behind.slots.set(1, .empty)
            }
        }
        if taken == .empty { return }
        locked(world, front, back) { state, behind, spinning in
            // CHANGED: and into the front only now.
            if state.slot(1) == .empty { state.slots.set(1, taken) }
        }
    }
    _ = consume removed
}

/// A copy of a walk that reads page `page`, with the use of the backing taken late.
private func lateWalk(_ world: CheckedWorld, _ front: ObjectRef, _ page: UInt64) -> UInt64 {
    var context = Sleepable()
    var object = front
    var held: [ObjectRef] = []
    while true {
        var frame: UInt32? = nil
        var next = ObjectRef.none
        world[object].withLock(&context) { state, spinning in
            if case .resident = state.slot(page).state {
                frame = state.change(page, &spinning) { $0.read() }
            } else {
                next = state.backingObject
            }
        }
        if let frame {
            let found = world.contents(frame)
            world[object].withLock(&context) { state, spinning in
                _ = state.change(page, &spinning) { $0.endRead() }
            }
            for object in held { _ = world.takeBack(object.rawValue) }
            return found
        }
        if next == .none { return 0 }
        // CHANGED: the lock is released by now.
        _ = world.keep(world.another(next))
        held.append(next)
        object = next
    }
}

/// A front over a back, which has both pages. One thread collapses, and one reads `page`.
/// With `levels` 3, the page read is in the object below the back.
private func collapseAndWalk(
    _ paths: Paths, page: UInt64, levels: Int, collapser: Collapser = .kernel, walker: Walker = .kernel
) -> (Model) -> Void {
    { model in
        let scene = Scene(model, paths)
        let world = scene.world
        var bottom = ObjectRef.none
        if levels == 3 { bottom = world.addObject(.anonymous, pages: 2, uses: 1, resident: [0: 5]) }
        let back = world.addObject(
            .anonymous, pages: 2, uses: 1, backing: bottom, resident: levels == 3 ? [1: 6] : [0: 5, 1: 6])
        let front = world.addObject(.anonymous, pages: 2, uses: 2, backing: back)
        let collapse: () -> Void = {
            if collapser != .kernel { return plantedCollapse(world, front, back, collapser) }
            var context = Sleepable()
            world.collapse(front, &context)
            if levels == 3 { world.collapse(front, &context) }
        }
        let walk: () -> Void = {
            let expected: UInt64 = page == 0 ? 5 : 6
            let found = walker == .lateUse
                ? lateWalk(world, front, page) : read(world, paths, front, page, made: 0) ?? 0
            model.expect(found == expected, "a page is missing: \(found) instead of \(expected)")
        }
        scene.run([("collapse", collapse), ("walk", walk)]) { [unowned world] in
            if world.isEnded(back) { paths.took("the back was taken out") }
            if levels == 3 && world.isEnded(bottom) { paths.took("the bottom was taken out") }
            if !world.isEnded(back) { paths.took("the back stayed") }
            return nil
        }
    }
}

// MARK: Two walkers for one missing page

private func twoWalkers(_ paths: Paths, silent: Bool = false) -> (Model) -> Void {
    { model in
        let scene = Scene(model, paths)
        let world = scene.world
        let file = world.addObject(.file, pages: 1, uses: 2)
        let fronts = [
            world.addObject(.anonymous, pages: 1, uses: 1, backing: file),
            world.addObject(.anonymous, pages: 1, uses: 1, backing: file),
        ]
        func walker(_ number: Int) -> () -> Void {
            {
                if silent && number == 0 { return silentClaim(world, file, made: 9) }
                let found = read(world, paths, fronts[number], 0, made: 9)
                model.expect(found == 9, "not the file's page")
            }
        }
        scene.run([("a", walker(0)), ("b", walker(1))]) { [unowned world] in
            if case .empty = world.peekSlot(file, 0).state { return "the file has no page" }
            return nil
        }
    }
}

// MARK: A truncation against somebody who puts a page in

private enum Putter {
    case kernel
    /// Looks at the size, and later puts the page in without a claim in between, and looks
    /// again under that hold of the lock.
    case looksAgain
    /// PLANTED: the same, and does not look again.
    case looksOnce
}

private func latePut(_ world: CheckedWorld, _ file: ObjectRef, again: Bool) {
    var context = Sleepable()
    let isThere = world[file].withLock(&context) { state, _ in 1 < state.pages }
    if !isThere { return }
    guard let frame = try? world.takeFrame() else { return }
    let isPut: Bool = world[file].withLock(&context) { state, _ in
        // CHANGED, when not `again`: the size is not looked at.
        if again && 1 >= state.pages { return false }
        var slot = PageSlot.empty
        slot.claim()
        slot.fill(frame)
        _ = slot.endRead()
        state.slots.set(1, slot)
        world.enter(frame, file, page: 1)
        return true
    }
    if !isPut { world.freeFrame(frame) }
}

private func truncation(_ paths: Paths, _ putter: Putter, shadowed: Bool) -> (Model) -> Void {
    { model in
        let scene = Scene(model, paths)
        let world = scene.world
        let file = world.addObject(.file, pages: 2, uses: 2)
        let front = shadowed ? world.addObject(.anonymous, pages: 2, uses: 1, backing: file) : file
        let put: () -> Void = {
            if putter != .kernel { return latePut(world, file, again: putter == .looksAgain) }
            _ = read(world, paths, front, 1, made: 3)
        }
        let cut: () -> Void = {
            var context = Sleepable()
            let me = world.currentThread(), woken = world.timesWoken(me)
            world.resize(file, to: 1, &context)
            if world.timesWoken(me) != woken { paths.took("the taker waited") }
        }
        scene.run([("put", put), ("cut", cut)]) { [unowned world] in
            world.peekSlot(file, 1) != .empty ? "a page is left behind the end of the file" : nil
        }
    }
}

// MARK: The suites

@Suite struct ObjectModels {
    @Test func aClaimAReaderAndATaker() {
        let paths = Paths()
        verify("a missing page", nil, preemptions: 1, onePage(paths, isResident: false))
        verify("a resident page", nil, preemptions: 1, onePage(paths, isResident: true))
        #expect(paths.taken.isSuperset(of: ["made it", "read in the first", "found it busy", "the taker waited"]),
                "\(paths.taken)")
    }

    @Test func plantedBugsOfASlotAreFound() {
        let paths = Paths()
        verify("a reader let in after leaving", .assertion, shorten: 0, preemptions: 2,
               onePage(paths, isResident: true, reader: .letIn))
        verify("the last reader wakes nobody", .deadlock, shorten: 0, preemptions: 1,
               onePage(paths, isResident: true, reader: .silentEnd))
        verify("a claim ends and wakes nobody", .deadlock, shorten: 0, preemptions: 1,
               onePage(paths, isResident: false, claimer: .silent))
    }

    @Test func collapseAgainstAWalk() {
        let paths = Paths()
        verify("the page is in the back", nil, collapseAndWalk(paths, page: 0, levels: 2))
        verify("the other page", nil, collapseAndWalk(paths, page: 1, levels: 2))
        verify("three levels", nil, collapseAndWalk(paths, page: 0, levels: 3))
        #expect(paths.taken.isSuperset(of: [
            "read below", "read in the first", "the back was taken out", "the back stayed", "the bottom was taken out",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsOfCollapseAreFound() {
        let paths = Paths()
        verify("the count under one lock", .assertion, shorten: 0, preemptions: 2,
               collapseAndWalk(paths, page: 1, levels: 2, collapser: .oneLock))
        verify("out of the back before into the front", .assertion, shorten: 0, preemptions: 2,
               collapseAndWalk(paths, page: 1, levels: 2, collapser: .apart))
        verify("the use taken late", .assertion, shorten: 0, preemptions: 2,
               collapseAndWalk(paths, page: 0, levels: 2, walker: .lateUse))
    }

    @Test func twoWalkersForOneMissingPage() {
        let paths = Paths()
        verify("two walkers", nil, preemptions: 2, twoWalkers(paths))
        #expect(paths.taken.isSuperset(of: ["made it", "read below", "found it busy"]), "\(paths.taken)")
    }

    @Test func aWalkerWhoIsNotWokenIsFound() {
        verify("a claim in the file wakes nobody", .deadlock, shorten: 0, preemptions: 1,
               twoWalkers(Paths(), silent: true))
    }

    @Test func aTruncationAgainstAPut() {
        let paths = Paths()
        verify("the file itself", nil, preemptions: 2, truncation(paths, .kernel, shadowed: false))
        verify("through a shadow", nil, preemptions: 2, truncation(paths, .kernel, shadowed: true))
        verify("a put without a claim", nil, preemptions: 2, truncation(paths, .looksAgain, shadowed: false))
        #expect(paths.taken.isSuperset(of: ["made it", "refused", "put refused", "the taker waited"]), "\(paths.taken)")
    }

    @Test func aSizeNotLookedAtAgainIsFound() {
        verify("the size not looked at again", .assertion, shorten: 0, preemptions: 2,
               truncation(Paths(), .looksOnce, shadowed: false))
    }
}
