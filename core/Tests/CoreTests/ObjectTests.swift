// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

/// What an entry of a map would be: a use of an object, and what its program must see.
private final class Top {
    /// The object, of which the entry has a use, kept as its word.
    var ref: ObjectRef
    /// A page's contents, or nil where nothing is promised.
    var seen: [UInt64?]
    /// Others see the object: a shadow before the first write.
    var needsCopy: Bool
    init(_ world: HostWorld, _ use: consuming HostUse, _ seen: [UInt64?], needsCopy: Bool = false) {
        ref = ObjectRef(world.keep(use))
        self.seen = seen
        self.needsCopy = needsCopy
    }
    /// Another use of the entry's object.
    func share(_ world: HostWorld) -> HostUse {
        let mine = world.takeBack(ref.rawValue)
        let another = world.share(mine)
        _ = world.keep(mine)
        return another
    }
    /// The entry's own use.
    func take(_ world: HostWorld) -> HostUse { world.takeBack(ref.rawValue) }
}

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var value = state
        value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
        value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
        return value ^ value >> 31
    }
}

private final class Run {
    let world = HostWorld.withThread()
    var tops: [Top] = []
    var random: Random
    var values: UInt64 = 0
    var collapses = 0
    var copies = 0
    var context = Sleepable()

    init(seed: Int) { random = Random(state: UInt64(seed)) }

    func addAnonymous(pages: Int) {
        let use = try! world.make(.anonymous, pages: UInt64(pages))
        tops.append(Top(world, use, Array(repeating: 0, count: pages)))
    }

    /// What a program would read, found without changing anything.
    func peek(_ object: ObjectRef, _ page: UInt64) -> UInt64? {
        var object = object, page = page
        while true {
            enum Found { case value(UInt64?), below(ObjectRef, UInt64) }
            let world = world
            let found: Found = world[object].withLock(&context) { state, _ in
                if page >= state.pages { return .value(state.kind == .file ? nil : 0) }
                let slot = state.slot(page)
                #expect(!slot.isBusy, "a claim or a leaving page is left behind")
                if case .resident(let frame, let readers) = slot.state {
                    #expect(readers == 0, "a reader is left behind")
                    return .value(world.contents(frame))
                }
                if state.hasBacking { return .below(state.backingObject, page + state.offset) }
                return .value(0)
            }
            switch found {
            case .value(let value): return value
            case .below(let next, let at): (object, page) = (next, at)
            }
        }
    }

    /// The objects behind a top, the top's first.
    func chain(_ object: ObjectRef) -> [ObjectRef] {
        var chain = [object]
        while true {
            let next = world[chain.last!].withLock(&context) { state, _ in state.backingObject }
            if next == .none { return chain }
            chain.append(next)
        }
    }

    func shadow(_ top: Top, offset: Int, pages: Int) throws(Errno) {
        let new = try world.makeShadow(of: top.share(world), offset: UInt64(offset), pages: UInt64(pages), &context)
        _ = top.take(world)
        top.ref = ObjectRef(world.keep(new))
        top.seen = Array(top.seen[offset..<offset + pages])
        top.needsCopy = false
    }

    /// A fault without its page tables. Nil when it was refused.
    func access(_ top: Top, _ page: Int, write value: UInt64?) throws(Errno) -> UInt64? {
        if value != nil && top.needsCopy { try shadow(top, offset: 0, pages: top.seen.count) }
        var walk = PageWalk(world, top.share(world), page: UInt64(page))
        var look: PageLook
        repeat { look = try walk.look(&context) } while look == .claimed || look == .down
        switch look {
        case .resident:
            if let below = walk.frameBelow {
                let isAbsent = walk.isStillEmptyAbove(&context)
                #expect(isAbsent)
                guard let value else { return world.contents(below) }
                let frame = try world.takeFrame()
                world.copy(below, to: frame)
                world.write(frame, value)
                let isPut = walk.put(frame, &context)
                #expect(isPut)
                copies += 1
                return value
            }
            if let value { world.write(walk.frame!, value) }
            return world.contents(walk.frame!)
        case .zero, .file:
            let frame = try world.takeFrame()
            world.zero(frame)
            if let value, look == .zero { world.write(frame, value) }
            let isPut = walk.put(frame, &context)
            #expect(isPut)
            if let value, look == .file {
                // Made in the file's object. A shadow copies it from there.
                if walk.frameBelow != nil {
                    let own = try world.takeFrame()
                    world.copy(frame, to: own)
                    world.write(own, value)
                    let isCopied = walk.put(own, &context)
                    #expect(isCopied)
                } else {
                    world.write(frame, value)
                }
            }
            return value ?? 0
        case .refused: return nil
        case .busy, .claimed, .down:
            Issue.record("a walk alone finds \(look)")
            return nil
        }
    }

    func end(_ top: Top) {
        if Bool.random(using: &random) {
            top.take(world).endForTest(world, &context)
        } else {
            _ = top.take(world)
        }
    }

    func step(limit: Int) {
        let index = Int.random(in: 0..<tops.count, using: &random)
        let top = tops[index]
        let pages = top.seen.count
        let page = Int.random(in: 0..<pages, using: &random)
        do throws(Errno) {
            switch Int.random(in: 0..<20, using: &random) {
            case 0..<6:
                values += 1
                _ = try access(top, page, write: values)
                top.seen[page] = values
            case 6..<9:
                let read = try access(top, page, write: nil)
                if let expected = top.seen[page] { #expect(read == expected) }
            case 9..<12:
                if tops.count >= limit { return }
                top.needsCopy = true
                tops.append(Top(world, top.share(world), top.seen, needsCopy: true))
            case 12..<14:
                if tops.count == 1 { return }
                tops.remove(at: index)
                end(top)
            case 14..<16:
                let links = chain(top.ref)
                let object = links.randomElement(using: &random)!
                let before = links.count
                world.collapse(object, &context)
                if chain(top.ref).count < before { collapses += 1 }
            case 16..<18:
                // As `munmap` of a part, when no other entry and no shadow has the object.
                if top.needsCopy || world.objects.uses[top.ref] != 1 { return }
                let to = Int.random(in: page..<pages, using: &random) + 1
                let hasBacking = world[top.ref].withLock(&context) { state, _ in state.hasBacking }
                world.takeOut(top.ref, UInt64(page)..<UInt64(to), &context)
                for gone in page..<to { top.seen[gone] = hasBacking ? nil : 0 }
            case 18:
                // A part of the entry goes, or all of it gets its shadow.
                let count = Int.random(in: 1...pages - page, using: &random)
                try shadow(top, offset: page, pages: count)
            default:
                if Bool.random(using: &random) { world.finishDropped() }
            }
        } catch {
            #expect(error == .ENOMEM)
        }
    }

    /// Every page through every top, and every frame in one slot.
    func check(_ step: Int, _ seed: Int) {
        for top in tops {
            for (page, expected) in top.seen.enumerated() {
                let found = peek(top.ref, UInt64(page))
                if let expected, found != expected {
                    Issue.record("seed \(seed), step \(step): page \(page) reads \(found as Any), not \(expected)")
                }
            }
        }
        var slots: [UInt32: Int] = [:]
        for ref in Array(world.objects.uses.keys) {
            let world = world
            world[ref].withLock(&context) { state, _ in
                var at: UInt64 = 0
                while let page = state.nextPage(from: at, before: .max) {
                    if case .resident(let frame, _) = state.slot(page).state {
                        slots[frame, default: 0] += 1
                        #expect(world.objects.frames[frame]?.state == .object(ref, page: page))
                    }
                    at = page + 1
                }
            }
        }
        #expect(slots.allSatisfy { $0.value == 1 } && slots.count == world.objects.frames.count)
    }

    func endAll() {
        world.objects.failEvery = 0
        while let top = tops.popLast() { end(top) }
        world.finishDropped()
        #expect(world.objects.live == 0)
        #expect(world.objects.frames.isEmpty && world.objects.framesTaken == world.objects.framesFreed)
        #expect(world.objects.nodes.isEmpty)
        #expect(world.objects.made == world.objects.destroyed)
    }
}

extension HostUse {
    fileprivate consuming func endForTest(_ world: HostWorld, _ context: inout Sleepable) {
        if let last = world.endUnlessLast(self) { world.end(lastUseOf: last, &context) }
    }
}

@Suite struct ObjectTests {
    @Test(arguments: 1...24)
    func treesOfShadowsAgainstCopies(seed: Int) {
        let run = Run(seed: seed)
        run.addAnonymous(pages: 1 + seed % 7)
        if seed % 3 == 0 { run.addAnonymous(pages: 80) }
        if seed % 4 == 0 { run.world.objects.failEvery = 3 + seed % 11 }
        for step in 0..<600 {
            run.step(limit: 2 + seed % 6)
            run.check(step, seed)
        }
        #expect(run.copies > 0)
        run.endAll()
    }

    /// The random runs go the ways that matter.
    @Test func theRunsCollapseAndRefuse() {
        var collapses = 0, refused = 0
        for seed in 100..<110 {
            let run = Run(seed: seed)
            run.addAnonymous(pages: 4)
            run.world.objects.failEvery = seed % 2 == 0 ? 5 : 0
            for _ in 0..<400 { run.step(limit: 5) }
            run.check(400, seed)
            collapses += run.collapses
            refused += run.world.objects.refused
            run.endAll()
        }
        #expect(collapses > 20 && refused > 20, "\(collapses) collapses, \(refused) refused")
    }

    /// A shell that forks: one child after another, and four that overlap.
    @Test(arguments: [1, 4])
    func chainsStayShort(overlap: Int) throws {
        let run = Run(seed: 1)
        run.addAnonymous(pages: 8)
        let parent = run.tops[0]
        var children: [Top] = []
        var longest = 0
        for round in 0..<10_000 {
            parent.needsCopy = true
            children.append(Top(run.world, parent.share(run.world), parent.seen, needsCopy: true))
            _ = try run.access(parent, round % 8, write: UInt64(round))
            parent.seen[round % 8] = UInt64(round)
            // The oldest ends.
            if children.count >= overlap { run.end(children.removeFirst()) }
            run.world.finishDropped()
            _ = try run.access(parent, (round + 3) % 8, write: nil)
            longest = max(longest, run.chain(parent.ref).count)
        }
        #expect(longest <= 8, "\(longest)")
        run.tops += children
        run.check(0, overlap)
        run.endAll()
    }

    /// Ends in a loop, also when the last use of the top is dropped.
    @Test(arguments: [false, true])
    func aLongChainEnds(isDropped: Bool) throws {
        let run = Run(seed: 2)
        let world = run.world
        var use = try world.make(.anonymous, pages: 4)
        var context = Sleepable()
        for link in 0..<10_000 {
            let new = try world.make(.anonymous, pages: 4)
            try world.withPage(world.object(new), UInt64(link % 4), isWrite: true, zeros: 0, &context) { frame in
                world.write(frame, UInt64(link))
            }
            var backing: HostUse? = consume use
            world[world.object(new)].withLock(&context) { state, _ in state.setBacking(backing.take()!, offset: 0) }
            use = consume new
        }
        #expect(world.objects.live == 10_001)
        if isDropped {
            _ = consume use
            world.finishDropped()
        } else {
            use.endForTest(world, &context)
        }
        #expect(world.objects.live == 0 && world.objects.frames.isEmpty && world.objects.nodes.isEmpty)
    }

    @Test func collapseKeepsWhatAHoleShows() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let bottom = try world.make(.anonymous, pages: 8)
        try world.withPage(world.object(bottom), 5, isWrite: true, zeros: 0, &context) { world.write($0, 5) }
        let middle = try world.makeShadow(of: bottom, offset: 0, pages: 4, &context)
        // It sticks out past the middle one, so page 5 reads as zeros.
        let front = try world.makeShadow(of: consume middle, offset: 0, pages: 8, &context)
        let ref = world.object(front)
        let behind = world[ref].withLock(&context) { state, _ in state.backingObject }
        world.collapse(ref, &context)
        #expect(world[ref].withLock(&context) { state, _ in state.backingObject } == behind)
        front.endForTest(world, &context)
        #expect(world.objects.live == 0)
    }

    @Test func aFileThatIsCut() throws {
        let run = Run(seed: 3)
        let world = run.world
        var context = Sleepable()
        let file = try world.make(.file, pages: 6)
        let ref = world.object(file)
        for page: UInt64 in 0..<4 {
            try world.withPage(ref, page, isWrite: true, zeros: 0, &context) { world.write($0, 100 + page) }
        }
        let shared = Top(world, world.share(file), [])
        let own = Top(world, consume file, [100, 101, 102, 103, 0, 0], needsCopy: true)
        #expect(try run.access(own, 1, write: 7) == 7)
        #expect(try run.access(own, 4, write: nil) == 0)
        // The page was made in the file's object.
        #expect(world[ref].withLock(&context) { state, _ in state.slot(4) != .empty })
        world.resize(ref, to: 2, &context)
        #expect(try run.access(own, 1, write: nil) == 7)
        #expect(try run.access(own, 0, write: nil) == 100)
        #expect(try run.access(own, 3, write: nil) == nil)
        #expect(try run.access(shared, 3, write: nil) == nil)
        #expect(try run.access(shared, 1, write: nil) == 101)
        // Grown again, the old bytes are gone.
        world.resize(ref, to: 6, &context)
        #expect(try run.access(shared, 3, write: nil) == 0)
        world[ref].withLock(&context) { state, _ in state.setDead() }
        // What is in memory stays readable, and nothing is made any more.
        #expect(try run.access(shared, 1, write: nil) == 101)
        #expect(try run.access(own, 0, write: nil) == 100)
        #expect(try run.access(shared, 5, write: nil) == nil)
        #expect(try run.access(own, 1, write: nil) == 7)
        #expect(try run.access(own, 2, write: nil) == nil)
        run.tops = [shared, own]
        run.endAll()
    }

    @Test func aHeldPageOutlivesItsObject() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let use = try world.make(.anonymous, pages: 2)
        let ref = world.object(use)
        var held: UInt32 = 0
        try world.withPage(ref, 0, isWrite: true, zeros: 0, &context) { frame in
            world.write(frame, 9)
            held = frame
        }
        try world.withPage(ref, 1, isWrite: true, zeros: 0, &context) { _ in }
        world.hold(held)
        world.takeOut(ref, 0..<1, &context)
        #expect(world.objects.frames.count == 2 && world.contents(held) == 9)
        use.endForTest(world, &context)
        #expect(world.objects.frames.count == 1 && world.objects.live == 0)
        world.dropHold(held)
        #expect(world.objects.frames.isEmpty)
    }

    @Test func thePageForTheKernel() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let zeros = try world.takeFrame()
        world.zero(zeros)
        let use = try world.make(.anonymous, pages: 1 << 40)
        let ref = world.object(use)
        #expect(try world.withPage(ref, 1 << 39, isWrite: false, zeros: zeros, &context) { $0 } == zeros)
        #expect(world.objects.nodes.isEmpty)
        // Each allocation in turn: the nodes, and the frame.
        var fail = 1
        while true {
            world.objects.failEvery = fail
            var isMade = true
            do throws(Errno) {
                try world.withPage(ref, 1 << 39, isWrite: true, zeros: zeros, &context) { world.write($0, 1) }
            } catch {
                isMade = false
                #expect(error == .ENOMEM)
            }
            world.objects.failEvery = 0
            if isMade { break }
            // No claim is left.
            #expect(world[ref].withLock(&context) { state, _ in state.slot(1 << 39) == .empty })
            fail += 1
        }
        #expect(fail > 2)
        #expect(try world.withPage(ref, 1 << 39, isWrite: false, zeros: zeros, &context) { world.contents($0) } == 1)
        use.endForTest(world, &context)
        world.freeFrame(zeros)
        #expect(world.objects.frames.isEmpty && world.objects.nodes.isEmpty)
    }
}
