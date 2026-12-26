// SPDX-License-Identifier: BSD-2-Clause
//
// Models of the console's way in and of a terminal (docs/lld/vnode-layer.md, devfs and
// tmpfs): the ring between the serial interrupt and the console's thread, and a reader that
// sleeps against input, a signal, the exit of the session's leader and a change of the
// foreground group. The steps are the kernel's (core/exec/ConsoleInput.swift and
// services/terminal/TtySteps.swift).
//
// A planted bug is another step in the place of the kernel's, marked CHANGED.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Signals
import TerminalDiscipline
import Testing

private struct Threads {
    let rig: Rig
    init(_ model: Model) {
        rig = Rig(model)
        rig.world.allAreBound = true
    }

    /// `started` gets the threads before any of them runs.
    func run(
        _ bodies: [(String, () -> Void)], started: ([ThreadRef]) -> Void = { _ in },
        _ wrong: @escaping () -> String?
    ) {
        var threads: [ThreadRef] = []
        for (number, body) in bodies.enumerated() {
            threads.append(rig.thread(body.0, bound: number, runsOn: number, body.1))
        }
        for number in bodies.indices { _ = rig.idle(number) }
        started(threads)
        for thread in threads { rig.cpu(first: thread) }
        rig.finish(wrong)
    }
}

private func locked<V: Waitable & ~Copyable>(
    _ lock: Box<V>, _ context: inout Sleepable, _ body: (inout V, inout Spinning) -> Void
) {
    _ = lock.locked(&context, next: { _, _ in }) { value, spinning in
        body(&value, &spinning)
        return false
    }
}

// MARK: The console's ring

private enum RingPlant { case nothing, kickDropped, kickNotAWork }

/// The interrupt puts two bytes into the ring; a writer of output kicks; the console's thread
/// ends when it has both bytes and has sent the output.
private func ring(_ paths: Paths, plant: RingPlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = Box(world, ConsoleRing(world))
        /// What waits to be sent, as the terminal's output queue is for the thread.
        let output = model.atomic("output", UInt64(0))
        let sent = model.atomic("sent", UInt64(0))
        let got = (model.plain("got") as Plain<UInt64>)

        func interrupt() {
            var context = Sleepable()
            for byte: UInt8 in [1, 2] {
                locked(lock, &context) { ring, spinning in ring.push(byte, world, &spinning) }
            }
        }
        func writer() {
            var context = Sleepable()
            _ = output.wrappingAdd(1, ordering: .releasing)
            locked(lock, &context) { ring, spinning in ring.kick(world, &spinning) }
        }
        func console() {
            var context = Sleepable()
            while got.load() < 2 || sent.load(ordering: .relaxed) < 1 {
                if plant == .kickNotAWork {
                    // CHANGED: only a byte ends the wait.
                    let _: Bool = try! Exec(world).wait(
                        lock, &context, reason: waitReason("console"), deadline: nil
                    ) { ring, _ in ring.count > 0 ? true : nil }
                } else {
                    waitForConsoleWork(lock, world, wantsByte: true, &context)
                }
                var byte: UInt8? = nil
                locked(lock, &context) { ring, _ in byte = ring.pop() }
                if let byte {
                    model.expect(UInt64(byte) == got.load() + 1, "a byte is lost or comes twice")
                    got.store(UInt64(byte))
                }
                if output.load(ordering: .acquiring) > sent.load(ordering: .relaxed) {
                    sent.store(1, ordering: .relaxed)
                    paths.took("sent")
                }
                if plant == .kickDropped {
                    // CHANGED: the kicks that came while it served are thrown away.
                    locked(lock, &context) { ring, _ in _ = ring.takeWork(wantsByte: false) }
                }
            }
            paths.took("served")
        }
        threads.run([("interrupt", interrupt), ("writer", writer), ("console", console)]) {
            got.value == 2 ? nil : "the thread got \(got.value) of 2 bytes"
        }
    }
}

// MARK: A reader

private typealias Terminal = Box<TtyState<CheckedWorld>>

private func terminal(_ world: CheckedWorld) -> Terminal {
    var termios = Termios(speed: 9600)
    termios.local &= ~LocalFlag.echo
    return Box(world, TtyState(world, try! Discipline(termios, inputCapacity: 128, outputCapacity: 248)))
}

/// One `read` of up to 8 bytes: what it got, and whether a signal ended it.
private func readOnce(
    _ lock: Terminal, _ world: CheckedWorld, generation: UInt64, revocations: UInt64, _ context: inout Sleepable
) -> (step: TtyReadStep?, count: Int) {
    var read = TtyRead(wanted: 8, moved: 0)
    var buffer = InlineArray<128, UInt8>(repeating: 0)
    do throws(Core.Failure) {
        let step = try ttyRead(
            lock, world, &read, generation: generation, revocations: revocations, doNotWait: false,
            clock: TtyClock(now: 0, tenth: 1), into: &buffer, &context)
        return (step, read.moved)
    } catch {
        return (nil, 0)
    }
}

private func generation(_ lock: Terminal, _ context: inout Sleepable) -> UInt64 {
    var found: UInt64 = 0
    locked(lock, &context) { state, _ in found = state.generation }
    return found
}

private enum ReaderPlant { case nothing, noWakeAtInput, revocationsAtRead }

/// A reader against a line that arrives and a signal for the reader. A read that the signal
/// ends loses nothing: the next one has the line.
private func readerAndSignal(_ paths: Paths, plant: ReaderPlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = terminal(world)
        let process = world.makeLock("process", .object)
        let pending = model.atomic("pending", UInt64(0))
        let exec = threads.rig.exec
        var reader = ThreadRef.none

        world.look = { [unowned world] in
            _ = world
            exec.clearOwnAttention(.signal)
            return pending.load(ordering: .sequentiallyConsistent) != 0 ? .interrupted(restart: true) : .waitAgain
        }

        func read() {
            var context = Sleepable()
            var result = readOnce(lock, world, generation: 0, revocations: 0, &context)
            if result.step == nil {
                paths.took("interrupted")
                // The signal is taken.
                pending.store(0, ordering: .sequentiallyConsistent)
                result = readOnce(lock, world, generation: 0, revocations: 0, &context)
            } else {
                paths.took("not interrupted")
            }
            model.expect(result.step == .done(2), "the line is not read")
        }
        func input() {
            var context = Sleepable()
            for byte: UInt8 in [97, 10] {
                if plant == .noWakeAtInput {
                    // CHANGED: the byte is queued, and nobody is told.
                    locked(lock, &context) { state, _ in _ = state.discipline.receive(byte) }
                } else {
                    _ = ttyReceive(lock, world, byte, &context)
                }
            }
        }
        func signal() {
            var context = Sleepable()
            pending.store(1, ordering: .sequentiallyConsistent)
            world.withLock(process, &context) { spinning in exec.post(.signal, to: reader, &spinning) }
        }
        threads.run([("reader", read), ("input", input), ("signal", signal)], started: { reader = $0[0] }) { nil }
    }
}

/// A reader against the exit of the session's leader, with half a line typed. A read that
/// began before the hang-up, or comes after it, ends with nothing.
private func readerAndExit(_ paths: Paths, plant: ReaderPlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = terminal(world)

        func read() {
            var context = Sleepable()
            var revocations: UInt64 = 0
            if plant == .revocationsAtRead {
                // CHANGED: the file notes the hang-ups when it reads, not when it is opened.
                locked(lock, &context) { state, _ in revocations = state.revocations }
            }
            var before = generation(lock, &context)
            var result = readOnce(lock, world, generation: before, revocations: revocations, &context)
            while result.step == .again {
                before = generation(lock, &context)
                result = readOnce(lock, world, generation: before, revocations: revocations, &context)
                paths.took("asked again")
            }
            model.expect(result.step == .done(0), "a dead terminal gives more than its end")
            paths.took("ended")
        }
        func leader() {
            var context = Sleepable()
            _ = ttyReceive(lock, world, 97, &context)
            locked(lock, &context) { state, spinning in state.hangUp(world, &spinning) }
        }
        threads.run([("reader", read), ("leader", leader)]) { nil }
    }
}

private enum ForegroundPlant { case nothing, generationAfterTheLook }

/// A job that is behind waits until the shell puts it in front, as `awaitForeground` does.
private func foreground(_ paths: Paths, plant: ForegroundPlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = terminal(world)
        let isInFront = model.atomic("in front", UInt64(0))

        func job() {
            var context = Sleepable()
            while true {
                var seen = plant == .nothing ? generation(lock, &context) : 0
                if isInFront.load(ordering: .acquiring) != 0 { break }
                if plant == .generationAfterTheLook {
                    // CHANGED: the generation is read after the question, so a change in
                    // between is not seen.
                    seen = generation(lock, &context)
                }
                try! ttyWaitForeground(lock, world, generation: seen, &context)
                paths.took("waited")
            }
            paths.took("in front")
        }
        func shell() {
            var context = Sleepable()
            isInFront.store(1, ordering: .releasing)
            locked(lock, &context) { state, spinning in state.foregroundChanged(world, &spinning) }
        }
        threads.run([("job", job), ("shell", shell)]) { nil }
    }
}

// MARK: A writer and a full queue

private enum FullPlant { case nothing, flushWakesNobody }

/// A writer that finds the queue full sleeps until it is flushed.
private func fullQueue(_ paths: Paths, plant: FullPlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = terminal(world)
        // No thread runs yet, so no lock is needed.
        let line = [UInt8](repeating: 98, count: 248)
        _ = lock.value.discipline.write(line.span.bytes)

        func writer() {
            var context = Sleepable()
            let one: [UInt8] = [99]
            var taken = 0
            while taken == 0 {
                taken = try! ttyWrite(lock, world, one.span.bytes, revocations: 0, doNotWait: false, &context)
                paths.took(taken == 0 ? "slept" : "wrote")
            }
        }
        func flusher() {
            var context = Sleepable()
            locked(lock, &context) { state, spinning in
                state.discipline.flush(input: false, output: true)
                // CHANGED when planted: nobody is told of the room.
                if plant == .nothing { state.outputFlushed(world, &spinning) }
            }
        }
        threads.run([("writer", writer), ("flusher", flusher)]) { nil }
    }
}

// MARK: Draining

private enum DrainPlant { case nothing, sentBeforeTheWire, noWakeWhenSent }

/// A drain returns only when the transmitter has put all it took on the wire.
private func drain(_ paths: Paths, plant: DrainPlant = .nothing) -> (Model) -> Void {
    { model in
        let threads = Threads(model)
        let world = threads.rig.world
        let lock = terminal(world)
        let wire = model.atomic("wire", UInt64(0))
        // No thread runs yet, so no lock is needed.
        let two: [UInt8] = [98, 99]
        _ = lock.value.discipline.write(two.span.bytes)

        func drainer() {
            var context = Sleepable()
            try! ttyDrain(lock, world, deadline: nil, revocations: 0, endsFor: .never, &context)
            model.expect(wire.load(ordering: .acquiring) == 2, "a drain returns before the output is out")
            paths.took("drained")
        }
        func transmitter() {
            var context = Sleepable()
            var piece = InlineArray<32, UInt8>(repeating: 0)
            let count = ttyTakeOutput(lock, world, into: &piece, &context)
            if count == 0 { return }
            if plant == .sentBeforeTheWire {
                // CHANGED: it says that they are out before they are.
                ttySent(lock, world, &context)
                wire.store(UInt64(count), ordering: .releasing)
            } else {
                wire.store(UInt64(count), ordering: .releasing)
                if plant == .noWakeWhenSent {
                    // CHANGED: nobody is told.
                } else {
                    ttySent(lock, world, &context)
                }
            }
        }
        threads.run([("drainer", drainer), ("transmitter", transmitter)]) { nil }
    }
}

// MARK: The tests

@Test func theConsolesRing() {
    let paths = Paths()
    verify("the console's ring", nil, preemptions: 2, ring(paths))
    #expect(paths.taken.isSuperset(of: ["sent", "served"]))
    verify("the console's ring", .deadlock, plant: "kicks thrown away", preemptions: 2,
           ring(Paths(), plant: .kickDropped))
    verify("the console's ring", .deadlock, plant: "a kick wakes nobody", preemptions: 2,
           ring(Paths(), plant: .kickNotAWork))
}

@Test func aReaderOfATerminal() {
    let signalled = Paths()
    verify("a reader, input and a signal", nil, preemptions: 2, readerAndSignal(signalled))
    #expect(signalled.taken.isSuperset(of: ["interrupted", "not interrupted"]))
    verify("a reader, input and a signal", .deadlock, plant: "input wakes nobody", preemptions: 2,
           readerAndSignal(Paths(), plant: .noWakeAtInput))
    let ended = Paths()
    verify("a reader and the leader's exit", nil, preemptions: 2, readerAndExit(ended))
    #expect(ended.taken.isSuperset(of: ["ended"]))
    verify("a reader and the leader's exit", .deadlock, plant: "the hang-ups noted at the read", preemptions: 2,
           readerAndExit(Paths(), plant: .revocationsAtRead))
}

@Test func theForegroundAndADrain() {
    let paths = Paths()
    verify("a job waits to be in front", nil, preemptions: 2, foreground(paths))
    #expect(paths.taken.isSuperset(of: ["waited", "in front"]))
    verify("a job waits to be in front", .deadlock, plant: "the generation read after the look", preemptions: 2,
           foreground(Paths(), plant: .generationAfterTheLook))
    let full = Paths()
    verify("a writer and a full queue", nil, preemptions: 2, fullQueue(full))
    #expect(full.taken.isSuperset(of: ["slept", "wrote"]))
    verify("a writer and a full queue", .deadlock, plant: "a flush wakes nobody", preemptions: 2,
           fullQueue(Paths(), plant: .flushWakesNobody))
    let drained = Paths()
    verify("a drain", nil, preemptions: 2, drain(drained))
    #expect(drained.taken.contains("drained"))
    verify("a drain", .assertion, plant: "sent before the wire", preemptions: 2,
           drain(Paths(), plant: .sentBeforeTheWire))
    verify("a drain", .deadlock, plant: "no wake when sent", preemptions: 2, drain(Paths(), plant: .noWakeWhenSent))
}
