// SPDX-License-Identifier: BSD-2-Clause
//
// Models of open files (docs/lld/vnode-layer.md, Open files): the kernel's steps of
// services/vfs for a descriptor's look-up and `close`, for the range lock of a vnode, and for
// the sleeping and waking of a pipe, over the kernel's wait.
//
// A planted bug is another step in the place of the kernel's, marked CHANGED. Where nothing is
// planted, all steps are the kernel's.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing
@testable import Vfs

private struct Threads {
    let rig: Rig
    init(_ model: Model) {
        rig = Rig(model)
        rig.world.allAreBound = true
    }

    func run(_ bodies: [(String, () -> Void)], _ wrong: @escaping () -> String?) {
        var threads: [ThreadRef] = []
        for (number, body) in bodies.enumerated() {
            threads.append(rig.thread(body.0, bound: number, runsOn: number, body.1))
        }
        for number in bodies.indices { _ = rig.idle(number) }
        for thread in threads { rig.cpu(first: thread) }
        rig.finish(wrong)
    }
}

// MARK: `close` against a read and a second `close`

/// A lock around what needs no wait list.
private final class SlotBox: WaitLock {
    unowned let world: CheckedWorld
    let lock: CheckedWorld.Lock
    var value: Slots<Int>

    init(_ world: CheckedWorld, _ value: consuming Slots<Int>) {
        self.world = world
        lock = world.makeLock("slots", .object)
        self.value = value
    }

    func locked(_ context: inout Sleepable, next: (borrowing Bool, inout Masked) -> Void,
                _ body: (inout Slots<Int>, inout Spinning) -> Bool) -> Bool {
        world.withLock(lock, &context, thenMasked: next) { spinning in body(&value, &spinning) }
    }
}

private func closeAgainstRead(_ paths: Paths, isPlanted: Bool = false) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        // One file, with the use of its one descriptor.
        let uses = model.atomic("uses", UInt64(1)), isClosed = (model.plain("closed") as Plain<UInt64>), closes = model.atomic("closes", UInt64(0))
        var table = try! SlotTable<Int>()
        _ = table.adopt(try! SlotTable<Int>.room(2))
        _ = table.put(0, at: 0)
        let slots = SlotBox(threads.rig.world, Slots(table: table))

        /// `Use.end`: the last one closes.
        func end() {
            let old = uses.wrappingSubtract(1, ordering: .acquiringAndReleasing).oldValue
            model.expect(old != 0, "a use is given back that was not counted")
            if old == 1 {
                model.expect(isClosed.load() == 0, "a file is closed twice")
                isClosed.store(1)
            }
        }
        func read() {
            var context = Sleepable()
            let found: Void? = lookUpSlot(slots, 0, &context) { (_: borrowing Int) in
                let old = uses.wrappingAdd(1, ordering: .relaxed).oldValue
                model.expect(old != 0, "a use of a closed file")
            }
            guard case .some = found else { return paths.took("read found nothing") }
            model.expect(isClosed.load() == 0, "a file is read after its close")
            paths.took("read")
            end()
        }
        func close() {
            var context = Sleepable()
            let isOpen: Bool
            if isPlanted {
                // CHANGED: the slot is freed after the use is ended.
                let found: Int? = lookUpSlot(slots, 0, &context) { (file: borrowing Int) in copy file }
                isOpen = found != nil
                if isOpen {
                    end()
                    _ = underLock(slots, &context) { slots, _ in slots.table.take(0) }
                }
            } else {
                isOpen = closeSlot(slots, 0, &context) { (_: consuming Int, _: inout Sleepable) in end() }
            }
            if isOpen { _ = closes.wrappingAdd(1, ordering: .relaxed) } else { paths.took("closed already") }
        }
        threads.run([("reader", read), ("first", close), ("second", close)]) {
            if closes.value != 1 { return "\(closes.value) closes of one descriptor succeeded" }
            return isClosed.value == 1 && uses.value == 0 ? nil : "the file is left open"
        }
    }
}

// MARK: The range lock

private enum RangePlant { case nothing, lookAndTakeInTwo, noWakeAtUnlock }

/// Two writers and a reader, on two places: one of them has to wait for a place.
private func ranges(_ paths: Paths, plant: RangePlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = Box(world, RangeList<CheckedWorld>(world, places: 2))
        // Who is in each of the two bytes: writers count 16.
        let inside = [model.atomic("byte 0", UInt64(0)), model.atomic("byte 1", UInt64(0))]

        func use(_ name: String, _ range: FileRange, isAlone: Bool) -> () -> Void {
            {
                var context = Sleepable()
                let place: Int
                if plant == .lookAndTakeInTwo {
                    // CHANGED: whether anybody is in the way is looked at in one hold of the
                    // lock, and the place taken in another.
                    waitUnder(lock, world, &context, "range") { list, _ -> Void? in
                        for index in 0..<2 where list.slots[index].ticket.load() != 0 {
                            let other = FileRange(list.slots[index].start.load(), list.slots[index].end.load())
                            if (isAlone || list.slots[index].isAlone.load() != 0) && range.overlaps(other) { return nil }
                        }
                        return ()
                    }
                    place = waitUnder(lock, world, &context, "range") { list, _ -> Int? in
                        list.enter(list.draw(), range, isAlone: isAlone)
                    }
                } else {
                    place = lockRange(lock, world, range, isAlone: isAlone, &context)
                }
                let weight: UInt64 = isAlone ? 16 : 1
                for byte in range.start..<range.end {
                    let old = inside[Int(byte)].wrappingAdd(weight, ordering: .relaxed).oldValue
                    model.expect(isAlone ? old == 0 : old < 16, "two ranges that are in each other's way")
                    if !isAlone && old != 0 { paths.took("two readers") }
                }
                for byte in range.start..<range.end { _ = inside[Int(byte)].wrappingSubtract(weight, ordering: .relaxed) }
                if plant == .noWakeAtUnlock {
                    // CHANGED: who waits is not woken.
                    underLock(lock, &context) { list, _ in list.free(place) }
                } else {
                    unlockRange(lock, world, place, &context)
                }
                paths.took(name)
            }
        }
        threads.run([
            ("writer", use("writer", FileRange(0, 2), isAlone: true)),
            ("reader", use("reader", FileRange(0, 1), isAlone: false)),
            ("other", use("other", FileRange(0, 2), isAlone: plant != .nothing)),
        ]) { nil }
    }
}

// MARK: Pipes

private struct ModelPipe: PipeHolder, ~Copyable {
    typealias Threads = CheckedWorld
    var pipe: PipeState<CheckedWorld>
    var waiters: WaitQueue<CheckedWorld> { borrow { pipe.readers } }
}

private enum PipePlant { case nothing, takenBackBeforeCount, noWakeOfWriters, noWakeAtClose }

/// Two writers of whole records of two bytes into a ring of three, one reader, who reads to
/// the end. The last writer closes.
private func pipe(_ paths: Paths, plant: PipePlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = Box(world, ModelPipe(pipe: PipeState(world, capacity: 3)))
        let ring = [(model.plain("ring 0") as Plain<UInt64>), (model.plain("ring 1") as Plain<UInt64>), (model.plain("ring 2") as Plain<UInt64>)]
        let writers = model.atomic("writers", UInt64(2))
        let got = (model.plain("got") as Plain<UInt64>), first = (model.plain("first of a record") as Plain<UInt64>)

        func write(_ number: UInt64) -> () -> Void {
            {
                var context = Sleepable()
                let span = try! beginWrite(lock, world, least: 2, most: 2, doNotWait: false, &context)!
                model.expect(span.count == 2, "a record is cut")
                for index in 0..<span.count { ring[(span.start + index) % 3].store(number) }
                if plant == .takenBackBeforeCount {
                    // CHANGED: the buffer is given back before the bytes count.
                    underLock(lock, &context) { value, _ in value.pipe.isTaken.store(0) }
                    underLock(lock, &context) { value, spinning in
                        value.pipe.count.store(value.pipe.count.load() + UInt64(span.count))
                        value.pipe.wakeBoth(world, &spinning)
                    }
                } else {
                    endWrite(lock, world, written: span.count, &context)
                }
                if writers.wrappingSubtract(1, ordering: .acquiringAndReleasing).oldValue == 1 {
                    if plant == .noWakeAtClose {
                        // CHANGED: the close wakes nobody.
                        underLock(lock, &context) { value, _ in value.pipe.isWriterGone.store(1) }
                    } else {
                        closePipe(lock, world, isReader: false, &context)
                    }
                }
                paths.took("wrote")
            }
        }
        func read() {
            var context = Sleepable()
            while true {
                guard let span = try! beginRead(lock, world, most: 3, doNotWait: false, hasSome: false, &context)
                else { break }
                for index in 0..<span.count {
                    let byte = ring[(span.start + index) % 3].load()
                    let count = got.load()
                    if count % 2 == 0 {
                        first.store(byte)
                    } else {
                        model.expect(first.load() == byte, "two records are mixed")
                    }
                    got.store(count + 1)
                }
                if plant == .noWakeOfWriters {
                    // CHANGED: room is made, and only the readers are told.
                    underLock(lock, &context) { value, spinning in
                        value.pipe.start.store((value.pipe.start.load() + UInt64(span.count)) % 3)
                        value.pipe.count.store(value.pipe.count.load() - UInt64(span.count))
                        value.pipe.isTaken.store(0)
                        value.pipe.readers.wakeAll(world, &spinning)
                    }
                } else {
                    endRead(lock, world, consumed: span.count, &context)
                }
            }
            paths.took("read to the end")
        }
        threads.run([("one", write(1)), ("two", write(2)), ("reader", read)]) {
            got.value == 4 ? nil : "the reader got \(got.value) of 4 bytes"
        }
    }
}

/// A read and a write that do not wait, and the reader that goes away under a writer.
private func pipeWithoutReader(_ paths: Paths) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = Box(world, ModelPipe(pipe: PipeState(world, capacity: 2)))
        threads.run([
            ("writer", {
                var context = Sleepable()
                // Fills the ring, and waits for room until the reader has gone.
                while let span = try! beginWrite(lock, world, least: 1, most: 2, doNotWait: false, &context) {
                    endWrite(lock, world, written: span.count, &context)
                }
                paths.took("no reader")
            }),
            ("reader", {
                var context = Sleepable()
                do throws(Core.Failure) {
                    if let span = try beginRead(lock, world, most: 2, doNotWait: true, hasSome: false, &context) {
                        endRead(lock, world, consumed: span.count, &context)
                        paths.took("read something")
                    }
                } catch {
                    model.expect(error == .errno(.EWOULDBLOCK), "another error than EAGAIN")
                    paths.took("would block")
                }
                closePipe(lock, world, isReader: true, &context)
            }),
        ]) { nil }
    }
}

// MARK: The tests

@Test func closeAgainstReadAndASecondClose() {
    let paths = Paths()
    verify("close against a read and a second close", nil, preemptions: 2, closeAgainstRead(paths))
    #expect(paths.taken.isSuperset(of: ["read", "read found nothing", "closed already"]))
    verify("close against a read and a second close", .assertion, plant: "the slot freed after the use is ended",
           preemptions: 2, closeAgainstRead(Paths(), isPlanted: true))
}

@Test func rangesOfAFile() {
    let paths = Paths()
    verify("the range lock", nil, preemptions: 2, ranges(paths))
    #expect(paths.taken.isSuperset(of: ["writer", "reader", "other", "two readers"]))
    verify("the range lock", .assertion, plant: "looked at and taken in two", preemptions: 2,
           ranges(Paths(), plant: .lookAndTakeInTwo))
    verify("the range lock", .deadlock, plant: "no wake at unlock", preemptions: 2,
           ranges(Paths(), plant: .noWakeAtUnlock))
}

@Test func sleepingAndWakingAtAPipe() {
    let paths = Paths()
    verify("a pipe", nil, preemptions: 1, pipe(paths))
    #expect(paths.taken.isSuperset(of: ["wrote", "read to the end"]))
    let gone = Paths()
    verify("a pipe without a reader", nil, preemptions: 1, pipeWithoutReader(gone))
    #expect(gone.taken.isSuperset(of: ["no reader", "read something", "would block"]))
    verify("a pipe", .assertion, plant: "the buffer given back before the count", preemptions: 1,
           pipe(Paths(), plant: .takenBackBeforeCount))
    verify("a pipe", .deadlock, plant: "no wake of the writers", preemptions: 1, pipe(Paths(), plant: .noWakeOfWriters))
    verify("a pipe", .deadlock, plant: "no wake at close", preemptions: 1, pipe(Paths(), plant: .noWakeAtClose))
}

// MARK: Against a plain model, one thread

/// Random ranges and the ring's arithmetic, without waiting, against what a plain list and a
/// plain queue say. One execution each.
@Test func rangesAndRingAgainstPlainModels() {
    var state: UInt64 = 9
    func next(_ bound: Int) -> Int {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Int((state >> 33) % UInt64(bound))
    }
    verify("ranges and a ring against plain models", nil) { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let ranges = Box(world, RangeList<CheckedWorld>(world))
        let ring = Box(world, ModelPipe(pipe: PipeState(world, capacity: 7)))
        let seed = state
        threads.run([("one", {
            state = seed
            var context = Sleepable()
            var held: [(place: Int, ticket: Int, range: FileRange, isAlone: Bool)] = []
            var drawn = 0, queued = 0
            for _ in 0..<60 {
                if next(2) == 0 && held.count < 8 {
                    let start = UInt64(next(6)), range = FileRange(start, start + 1 + UInt64(next(3)))
                    let isAlone = next(3) == 0
                    let entered: Int = underLock(ranges, &context) { list, _ in
                        let place = list.enter(list.draw(), range, isAlone: isAlone)!
                        return list.isBlocked(place) ? -1 - place : place
                    }
                    let place = entered < 0 ? -1 - entered : entered
                    let isBlocked = held.contains { $0.range.overlaps(range) && (isAlone || $0.isAlone) }
                    model.expect((entered < 0) == isBlocked, "blocked as the list says not")
                    held.append((place, drawn, range, isAlone))
                    drawn += 1
                } else if !held.isEmpty {
                    let which = held.remove(at: next(held.count))
                    underLock(ranges, &context) { list, _ in list.free(which.place) }
                    for other in held {
                        let wanted = held.contains {
                            $0.ticket < other.ticket && $0.range.overlaps(other.range) && ($0.isAlone || other.isAlone)
                        }
                        let found: Bool = underLock(ranges, &context) { list, _ in list.isBlocked(other.place) }
                        model.expect(found == wanted, "blocked as the list says not")
                    }
                }

                let amount = 1 + next(7)
                if next(2) == 0 {
                    if let span = try? beginWrite(ring, world, least: 1, most: amount, doNotWait: true, &context) {
                        model.expect(span.count == min(amount, 7 - queued), "room that is not there")
                        endWrite(ring, world, written: span.count, &context)
                        queued += span.count
                    } else {
                        model.expect(queued == 7, "no room in a ring with room")
                    }
                } else {
                    if let span = try? beginRead(ring, world, most: amount, doNotWait: true, hasSome: false, &context) {
                        model.expect(span.count == min(amount, queued), "bytes that are not there")
                        endRead(ring, world, consumed: span.count, &context)
                        queued -= span.count
                    } else {
                        model.expect(queued == 0, "no bytes in a ring with bytes")
                    }
                }
            }
        })]) { nil }
    }
}
