// SPDX-License-Identifier: BSD-2-Clause
// The object layer and the map, with faults, fork and holding, against a model that copies
// everything at fork: each byte is compared (docs/lld/address-spaces.md, Tests).
import Arch
@testable import Core
import KernelFoundation
import Maps
import Testing

/// What a page of a program reads as. A *view* reads what is behind it until it is written,
/// as a private mapping of a file does and a shadow. Two entries that share have one.
private final class Cell {
    private var own: UInt64?
    private let behind: Cell?
    init(_ value: UInt64) { (own, behind) = (value, nil) }
    init(behind: Cell) { (own, self.behind) = (nil, behind) }
    var value: UInt64 { own ?? behind!.value }
    var isView: Bool { own == nil }
    func write(_ value: UInt64) { own = value }
    /// What a child gets that copies it: the value as it is now if it is this cell's, and
    /// what is behind otherwise.
    func copy() -> Cell { own.map(Cell.init) ?? Cell(behind: behind!) }
}

private struct Page {
    var protection: Protection
    var cell: Cell
    var isShared: Bool
    var inheritance: Inheritance
    var isGuard = false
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

private let readWrite = Protection.read.union(.write)
/// The pages that a program of these tests has: `base ..< base + span`.
private let base: UInt64 = 16
private let span: UInt64 = 24
private let filePages: UInt64 = 8

private let layout = MapLayout(first: 1, end: 1 << 20, text: 8, heapEnd: 1 << 12)

private final class Process {
    let space: HostSpace
    var pages: [UInt64: Page] = [:]
    init(_ space: HostSpace) { self.space = space }
}

private final class Held {
    var held: HeldPages<HostWorld>?
    init(_ held: consuming HeldPages<HostWorld>) { self.held = consume held }
}

private final class Run {
    let world = HostWorld.withThread()
    var processes: [Process] = []
    var random: Random
    var values: UInt64 = 0
    var context = Sleepable()
    var file: HostUse?
    let fileCells = (0..<Int(filePages)).map { _ in Cell(0) }
    var held: [Held] = []
    var copiesAtFork = 0
    var refusedByMemory = 0

    init(seed: Int) {
        random = Random(state: UInt64(seed))
        file = try! world.make(.file, pages: filePages)
        processes.append(Process(HostSpace(world, ProgramMap(world, layout))))
    }

    func next() -> UInt64 {
        values += 1
        return values
    }

    func number(_ range: Range<UInt64>) -> UInt64 { UInt64.random(in: range, using: &random) }
    func pick(_ protections: [Protection]) -> Protection { protections.randomElement(using: &random)! }

    func range() -> PageSpan {
        let first = base + number(0..<span)
        return PageSpan(first: first, count: 1 + number(0..<min(6, base + span - first)))
    }

    // MARK: A program's accesses

    private func frame(_ process: Process, _ page: UInt64, _ wanted: Protection) -> UInt32? {
        guard case .page(let frame, let rights, _) = world.entry(process.space.tables, page: page, &context),
              rights.contains(wanted) else { return nil }
        return frame
    }

    /// An access as the CPU makes it: through the tables, and by a fault where they refuse.
    /// Nil when there was no memory.
    func access(_ process: Process, _ page: UInt64, write value: UInt64?) -> UInt64? {
        let wanted: Protection = value == nil ? .read : .write
        let expected = process.pages[page]
        for _ in 0..<3 {
            if let frame = frame(process, page, wanted) {
                let model = try! #require(expected, "page \(page) is mapped and should not be")
                #expect(model.protection.contains(wanted))
                if let value {
                    world.write(frame, value)
                    model.cell.write(value)
                    return value
                }
                return world.contents(frame)
            }
            do throws(FaultRefusal) {
                try process.space.fault(page, value == nil ? .read : .write, holding: false, grows: true, &context)
            } catch {
                switch error {
                case .noMemory:
                    refusedByMemory += 1
                    #expect(world.objects.refused > 0)
                    if value != nil { complete(process, page) }
                case .notMapped:
                    #expect(expected == nil, "page \(page) should be mapped")
                case .forbidden:
                    #expect(expected.map { $0.isGuard || !$0.protection.contains(wanted) } ?? false, "page \(page)")
                case .noPage, .failed:
                    Issue.record("page \(page): \(error)")
                }
                return nil
            }
        }
        Issue.record("page \(page) faults again and again")
        return nil
    }

    /// A write that was refused for want of memory may have made the copy of a private view
    /// already, as on stock, and from then on the program may or may not see what is written
    /// behind it. So the write is made after all, which ends the doubt.
    private func complete(_ process: Process, _ page: UInt64) {
        guard let model = process.pages[page], model.cell.isView, model.protection.contains(.write) else { return }
        let failing = world.objects.failEvery
        world.objects.failEvery = 0
        #expect(access(process, page, write: next()) != nil)
        world.objects.failEvery = failing
    }

    /// A read or write through a hold, as I/O makes them.
    func hold(_ process: Process, _ page: UInt64, write value: UInt64?, count: Int) {
        let before = world.objects.refused
        let held = process.space.hold(page << 12, count: count << 12, value == nil ? .read : .write, grows: true, &context)
        for index in 0..<held.pages {
            let at = page + UInt64(index)
            guard let model = process.pages[at] else {
                Issue.record("page \(at) is held and is not mapped")
                continue
            }
            if let value {
                #expect(model.protection.contains(.write))
                world.write(held.frame(index), value)
                model.cell.write(value)
            } else {
                #expect(world.contents(held.frame(index)) == model.cell.value, "held page \(at)")
            }
        }
        if held.pages < count, process.pages[page + UInt64(held.pages)].map({
            $0.isGuard || !$0.protection.contains(value == nil ? .read : .write)
        }) ?? true {} else if held.pages < count && world.objects.refused == before {
            Issue.record("only \(held.pages) of \(count) pages from \(page) are held")
        }
        if value != nil && held.pages < count { complete(process, page + UInt64(held.pages)) }
        if Bool.random(using: &random) { self.held.append(Held(held)) }
    }

    // MARK: Calls

    func map(_ process: Process) {
        let range = range()
        let protection = pick([readWrite, readWrite, .read])
        let kind = number(0..<8)
        var request = MapRequest<HostWorld>(.fixed(range.first), pages: range.count, protection)
        let isShared = kind == 1 || kind == 3
        request.isShared = isShared
        let offset = number(0..<filePages - min(range.count, filePages - 1))
        if kind == 2 || kind == 3 {
            request.object = world.share(file!)
            request.offset = offset
        }
        if kind == 4 {
            request.contents = .guardPages
            request.protection = .none
        }
        // A file of 8 pages has no more for a longer mapping.
        let count = kind == 2 || kind == 3 ? min(range.count, filePages - offset) : range.count
        request.pages = count
        do throws(Errno) {
            _ = try process.space.map(request, &context)
        } catch {
            #expect(error == .ENOMEM)
            return
        }
        for page in range.first..<range.first + count {
            let cell: Cell = switch kind {
            case 2: Cell(behind: fileCells[Int(offset + page - range.first)])
            case 3: fileCells[Int(offset + page - range.first)]
            default: Cell(0)
            }
            process.pages[page] = Page(
                protection: kind == 4 ? .none : protection, cell: cell, isShared: isShared,
                inheritance: isShared ? .share : .copy, isGuard: kind == 4)
        }
    }

    func unmap(_ process: Process) {
        let range = range()
        do throws(Errno) {
            try process.space.unmap(range, &context)
        } catch {
            #expect(error == .ENOMEM)
            return
        }
        for page in range.first..<range.end { process.pages[page] = nil }
    }

    func protect(_ process: Process) {
        let range = range()
        let protection = pick([readWrite, .read, .none, readWrite])
        do throws(Errno) {
            try process.space.protect(range, protection, &context)
        } catch {
            #expect(error == .ENOMEM)
            return
        }
        for page in range.first..<range.end where process.pages[page]?.isGuard == false {
            process.pages[page]!.protection = protection
        }
    }

    func inherit(_ process: Process) {
        let range = range()
        let inheritance = [Inheritance.share, .copy, .none, .zero].randomElement(using: &random)!
        do throws(Errno) {
            try process.space.setInheritance(range, inheritance, &context)
        } catch {
            #expect(error == .ENOMEM)
            return
        }
        for page in range.first..<range.end where process.pages[page] != nil {
            if process.pages[page]!.isGuard && inheritance == .zero { continue }
            process.pages[page]!.inheritance = inheritance
        }
    }

    func fork(_ parent: Process) {
        let map: ProgramMap<HostWorld>
        do throws(Errno) {
            map = try parent.space.forkMap(&context)
        } catch {
            #expect(error == .ENOMEM)
            // The parent's entries may need a copy now, which no program sees.
            return
        }
        let child = Process(HostSpace(world, map))
        for (number, page) in parent.pages.sorted(by: { $0.key < $1.key }) {
            var new = page
            switch page.isGuard && page.inheritance != .none ? .copy : page.inheritance {
            case .none: continue
            case .zero:
                new.cell = Cell(0)
                new.isShared = false
                new.inheritance = .zero
            case .share:
                parent.pages[number]!.isShared = true
                new.isShared = true
            case .copy:
                if page.isGuard { break }
                if page.isShared {
                    // Both see what the others write there until they write.
                    parent.pages[number]!.cell = Cell(behind: page.cell)
                    new.cell = Cell(behind: page.cell)
                    parent.pages[number]!.isShared = false
                    new.isShared = false
                } else {
                    new.cell = page.cell.copy()
                }
                copiesAtFork += 1
            }
            child.pages[number] = new
        }
        processes.append(child)
    }

    func end(_ process: Process) {
        processes.removeAll { $0 === process }
        process.space.endAll(&context)
    }

    func free(_ process: Process) {
        let range = range()
        do throws(Errno) {
            try process.space.free(range, &context)
        } catch {
            #expect(error == .ENOMEM)
            return
        }
        // Each page is what it was, or zeros if it may be thrown away. Which, a read says.
        let failing = world.objects.failEvery
        world.objects.failEvery = 0
        for number in range.first..<range.end {
            guard let page = process.pages[number], !page.isGuard, page.protection.contains(.read) else { continue }
            guard let read = access(process, number, write: nil) else { continue }
            if read == 0 && !page.isShared && !page.cell.isView {
                page.cell.write(0)
            } else {
                #expect(read == page.cell.value, "page \(number) after madvise")
            }
        }
        world.objects.failEvery = failing
    }

    func step(limit: Int) {
        let process = processes.randomElement(using: &random)!
        let page = base + number(0..<span)
        switch number(0..<32) {
        case 0..<8: _ = access(process, page, write: next())
        case 8..<13:
            if let read = access(process, page, write: nil) {
                #expect(read == process.pages[page]?.cell.value, "page \(page) of \(processes.count)")
            }
        case 13..<16: map(process)
        case 16..<18: unmap(process)
        case 18..<20: protect(process)
        case 20: inherit(process)
        case 21..<24: if processes.count < limit { fork(process) }
        case 24: if processes.count > 1 { end(process) }
        case 25: free(process)
        case 26..<28: hold(process, page, write: Bool.random(using: &random) ? next() : nil, count: 1 + Int(number(0..<3)))
        case 28: if !held.isEmpty { held.remove(at: Int(number(0..<UInt64(held.count)))).held = nil }
        case 29:
            let before = world.objects.refused
            var value = next()
            let bytes = withUnsafeBytes(of: &value) { Array($0) }
            do throws(Errno) {
                try process.space.write(bytes.span.bytes, at: page << 12, &context)
                if let model = process.pages[page], model.protection.contains(.write) {
                    model.cell.write(values)
                } else {
                    Issue.record("page \(page) is written, and may not be")
                }
            } catch {
                #expect(error == .EFAULT)
                // A part of 8 bytes is the page's own, so nothing was written.
                #expect(process.pages[page].map { !$0.protection.contains(.write) } ?? true || world.objects.refused > before)
                complete(process, page)
            }
        default: if Bool.random(using: &random) { world.finishDropped() }
        }
    }

    /// Every entry of every page table shows its program the right bytes, with no more rights
    /// than it has, and has its record.
    func check(_ step: Int, _ seed: Int) {
        var entries = 0
        for (index, process) in processes.enumerated() {
            for (page, entry) in world.spaces.tables[process.space.tables.rawValue]!.entries {
                guard case .page(let frame, let rights, _) = entry else {
                    Issue.record("seed \(seed), step \(step): an entry is left that is not valid")
                    continue
                }
                entries += 1
                guard let model = process.pages[page], !model.isGuard else {
                    Issue.record("seed \(seed), step \(step): process \(index) maps page \(page), which it has not")
                    continue
                }
                if rights.contains(.write) && !model.protection.contains(.write) {
                    Issue.record("seed \(seed), step \(step): process \(index) may write page \(page), and may not")
                }
                if world.contents(frame) != model.cell.value {
                    Issue.record("""
                        seed \(seed), step \(step): process \(index) sees \(world.contents(frame)) at page \(page), \
                        not \(model.cell.value)
                        """)
                }
            }
        }
        #expect(entries == world.spaces.records.count, "seed \(seed), step \(step)")
        #expect(world.spaces.references.values.allSatisfy { $0 == 1 })
    }

    /// Every page of every process, by faults.
    func readAll() {
        world.objects.failEvery = 0
        for process in processes {
            for (number, page) in process.pages where !page.isGuard && page.protection.contains(.read) {
                #expect(access(process, number, write: nil) == page.cell.value, "page \(number)")
            }
        }
    }

    func endAll() {
        world.objects.failEvery = 0
        while let holder = held.popLast() { holder.held = nil }
        while let process = processes.last { end(process) }
        file = nil
        world.finishDropped()
        #expect(world.objects.live == 0)
        #expect(world.objects.frames.isEmpty && world.objects.framesTaken == world.objects.framesFreed)
        #expect(world.objects.nodes.isEmpty)
        #expect(world.objects.made == world.objects.destroyed)
        #expect(world.spaces.records.isEmpty)
    }
}

private struct Refusing: @unchecked Sendable {
    let objects: HostObjects
}

@Suite struct MapTests {
    /// The same runs with each allocation failing in turn: of frames, objects, index nodes,
    /// tables, records and the nodes of the map.
    @Test(arguments: [3, 5, 11])
    func eachAllocationFails(seed: Int) {
        var fail = 1
        while true {
            let run = Run(seed: seed)
            let refusing = Refusing(objects: run.world.objects)
            var isRefused = false
            run.world.objects.failAt = fail
            HostMemoryFailure.$isRefused.withValue({ refusing.objects.isRefused() }) {
                for step in 0..<120 {
                    run.step(limit: 4)
                    run.check(step, seed)
                }
            }
            isRefused = run.world.objects.refused > 0
            run.world.objects.failAt = 0
            run.readAll()
            run.endAll()
            if !isRefused { break }
            fail += 1
        }
        #expect(fail > 100, "\(fail)")
    }

    // MARK: Placing

    private func request(
        _ place: MapRequest<HostWorld>.Place, pages: UInt64, _ protection: Protection = readWrite
    ) -> MapRequest<HostWorld> {
        MapRequest(place, pages: pages, protection)
    }

    private func page(_ space: HostSpace, _ request: consuming MapRequest<HostWorld>) throws(Errno) -> UInt64 {
        var context = Sleepable()
        return try space.map(request, &context) >> 12
    }

    /// `#expect` cannot take apart an expression with a request in it.
    private func expect(_ isRight: Bool, _ at: SourceLocation = #_sourceLocation) {
        #expect(isRight, sourceLocation: at)
    }

    private func refused(_ space: HostSpace, _ errno: Errno, _ request: consuming MapRequest<HostWorld>) -> Bool {
        do throws(Errno) {
            _ = try page(space, request)
        } catch {
            return error == errno
        }
        return false
    }

    @Test func whereAMappingGoes() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let space = HostSpace(world, ProgramMap(world, layout))
        // Without a hint it goes past the heap, and lies with what came before.
        expect(try page(space, request(.anywhere(hint: 0), pages: 4)) == layout.heapEnd)
        expect(try page(space, request(.anywhere(hint: 0), pages: 4)) == layout.heapEnd + 4)
        // A hint in the program's image or its heap is moved past them.
        expect(try page(space, request(.anywhere(hint: 100), pages: 1)) == layout.heapEnd + 8)
        // One below the image, and one far above, are kept.
        expect(try page(space, request(.anywhere(hint: 2), pages: 2)) == 2)
        expect(try page(space, request(.anywhere(hint: 1 << 19), pages: 2)) == 1 << 19)
        // No room from the hint on: from the end of the heap.
        expect(try page(space, request(.anywhere(hint: layout.end - 1), pages: 2)) == layout.heapEnd + 9)
        // Where asked: in place of what is there, or not at all.
        expect(refused(space, .ENOMEM, request(.exclusive(layout.heapEnd), pages: 1)))
        expect(try page(space, request(.fixed(layout.heapEnd), pages: 1)) == layout.heapEnd)
        expect(try page(space, request(.exclusive(1000), pages: 1)) == 1000)
        expect(refused(space, .EINVAL, request(.fixed(layout.end), pages: 1)))
        expect(refused(space, .EINVAL, request(.fixed(0), pages: 1)))
        expect(refused(space, .ENOMEM, request(.anywhere(hint: 0), pages: layout.end)))
        expect(refused(space, .EINVAL, request(.anywhere(hint: 0), pages: 0)))
        var aligned = request(.anywhere(hint: 0), pages: 1)
        aligned.alignment = 512
        expect(try page(space, aligned) % 512 == 0)
        var odd = request(.fixed(513), pages: 1)
        odd.alignment = 512
        expect(refused(space, .EINVAL, odd))
        var more = request(.anywhere(hint: 0), pages: 1)
        more.maximum = .read
        expect(refused(space, .EACCES, more))
        space.endAll(&context)
        world.finishDropped()
        #expect(world.objects.live == 0 && world.spaces.records.isEmpty)
    }

    @Test func theLimitAndTheGuards() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        var limits = MapLimits()
        limits.addressSpace = 8
        let space = HostSpace(world, ProgramMap(world, layout, limits))
        var guardPages = request(.anywhere(hint: 0), pages: 100, .none)
        guardPages.contents = .guardPages
        // A guard is not counted.
        let at = try page(space, guardPages)
        _ = try page(space, request(.anywhere(hint: 0), pages: 8))
        expect(refused(space, .ENOMEM, request(.anywhere(hint: 0), pages: 1)))
        #expect(throws: FaultRefusal.forbidden) {
            try space.fault(at, .read, holding: false, grows: true, &context)
        }
        // A protection that an entry's maximum does not allow changes nothing.
        try space.unmap(PageSpan(first: layout.first, end: layout.end), &context)
        var readOnly = request(.fixed(at), pages: 2, .read)
        readOnly.maximum = .read
        _ = try page(space, readOnly)
        do throws(Errno) {
            try space.protect(PageSpan(first: at, count: 2), readWrite, &context)
            Issue.record("write is given beyond the maximum")
        } catch {
            #expect(error == .EACCES)
        }
        #expect(throws: FaultRefusal.forbidden) {
            try space.fault(at, .write, holding: false, grows: true, &context)
        }
        space.endAll(&context)
        world.finishDropped()
        #expect(world.objects.live == 0 && world.spaces.records.isEmpty)
    }

    @Test func aStackGrows() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        var limits = MapLimits()
        limits.stack = 100
        limits.stackStep = 16
        let space = HostSpace(world, ProgramMap(world, layout, limits))
        var stack = request(.fixed(1000), pages: 200)
        stack.contents = .stack(guardPages: 1, isMain: true)
        _ = try page(space, stack)
        func touch(_ page: UInt64, grows: Bool = true) -> FaultRefusal? {
            do throws(FaultRefusal) {
                try space.fault(page, .write, holding: false, grows: grows, &context)
            } catch {
                return error
            }
            return nil
        }
        func pages() -> UInt64 { space.map.size }
        // The top is there, and only it.
        #expect(pages() == 16)
        #expect(touch(1199) == nil)
        // Not for another's hold.
        #expect(touch(1183, grows: false) == .forbidden)
        #expect(touch(1183) == nil)
        #expect(pages() == 32)
        #expect(touch(1150) == nil)
        #expect(pages() == 64)
        // The limit of the main stack, to which a step is cut.
        #expect(touch(1099) == .forbidden)
        #expect(touch(1100) == nil)
        #expect(pages() == 100)
        // Unmapped, it counts no more, and what is left of the gap has no stack above.
        try space.unmap(PageSpan(first: 1100, count: 100), &context)
        #expect(pages() == 0)
        #expect(touch(1099) == .forbidden)

        var other = request(.fixed(4000), pages: 20)
        other.contents = .stack(guardPages: 2, isMain: false)
        _ = try page(space, other)
        // All but the guard, which no access ever reaches.
        #expect(touch(4002) == nil)
        #expect(touch(4001) == .forbidden)
        #expect(touch(4000) == .forbidden)
        #expect(touch(3999) == .notMapped)
        space.endAll(&context)
        world.finishDropped()
        #expect(world.objects.live == 0 && world.spaces.records.isEmpty && world.objects.frames.isEmpty)
    }

    /// Whoever writes a frame by the kernel's own mapping of it says that the instruction
    /// cache no longer agrees. QEMU shows nothing when this is missing.
    @Test func aWriteFromOutsideForgetsThatAFrameCanBeRun() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let space = HostSpace(world, ProgramMap(world, layout))
        let at: UInt64 = 1000
        _ = try page(space, request(.fixed(at), pages: 1, readWrite.union(.execute)))
        func frame(_ wanted: PageFault.Wanted) -> UInt32 {
            let held = space.hold(at << 12, count: 1, wanted, grows: false, &context)
            return held.frame(0)
        }
        /// An execute fault enters the page to be run, and notes that it was made ready.
        func run() throws -> UInt32 {
            try space.fault(at, .execute, holding: false, grows: false, &context)
        }
        let first = try run()
        #expect(world.objects.frames[first]!.isFetchable)
        // To read it for somebody else changes nothing.
        #expect(frame(.read) == first && world.objects.frames[first]!.isFetchable)
        // A hold for I/O into it, and `write`, do.
        #expect(frame(.write) == first && !world.objects.frames[first]!.isFetchable)
        // Entered anew, it is made ready again.
        try space.protect(PageSpan(first: at, count: 1), .none, &context)
        try space.protect(PageSpan(first: at, count: 1), .read.union(.execute), &context)
        #expect(try run() == first && world.objects.frames[first]!.isFetchable)
        try space.protect(PageSpan(first: at, count: 1), readWrite, &context)
        let word = [UInt8](repeating: 1, count: 8)
        try word.withUnsafeBytes { bytes in try space.write(bytes.bytes, at: at << 12, &context) }
        #expect(!world.objects.frames[first]!.isFetchable)
        space.endAll(&context)
        world.finishDropped()
        #expect(world.objects.live == 0 && world.spaces.records.isEmpty)
    }

    /// A shell that forks, with one child at a time and with four, and few pages or many: no
    /// fault walks past the page that it finds, so the shadows must see to the chain.
    @Test(arguments: [1, 4], [1, 4, 8])
    func chainsStayShort(overlap: Int, pages: UInt64) throws {
        let run = Run(seed: 1)
        let parent = run.processes[0]
        _ = try parent.space.map(MapRequest(.fixed(base), pages: pages, readWrite), &run.context)
        for page in base..<base + pages {
            parent.pages[page] = Page(protection: readWrite, cell: Cell(0), isShared: false, inheritance: .copy)
        }
        var longest = 0
        for round in 0..<2000 {
            run.fork(parent)
            _ = run.access(parent, base + UInt64(round) % pages, write: run.next())
            if round % 3 == 0 {
                _ = run.access(run.processes.last!, base + UInt64(round + 1) % pages, write: run.next())
            }
            if run.processes.count > overlap { run.end(run.processes[1]) }
            longest = max(longest, parent.space.chainLength(at: base << 12, &run.context))
        }
        #expect(longest > 1 && longest <= 8, "\(longest)")
        run.readAll()
        run.endAll()
    }

    @Test(arguments: 1...40)
    func againstAModelThatCopies(seed: Int) {
        let run = Run(seed: seed)
        if seed % 4 == 0 { run.world.objects.failEvery = 4 + seed % 13 }
        for step in 0..<800 {
            run.step(limit: 2 + seed % 5)
            run.check(step, seed)
            if step % 100 == 99 {
                let failing = run.world.objects.failEvery
                run.readAll()
                run.world.objects.failEvery = failing
            }
        }
        if seed % 4 == 0 { #expect(run.world.objects.refused > 0) } else { #expect(run.copiesAtFork > 0) }
        run.endAll()
    }
}
