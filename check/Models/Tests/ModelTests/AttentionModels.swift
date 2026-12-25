// SPDX-License-Identifier: BSD-2-Clause
// The model "Attention" of docs/lld/syscall-path.md, Tests: `Exec.wait` with `endsFor`,
// `WaitQueue`, `Exec.post`, and `reschedule` and `makeReady` below them.
//
// What `lookAtAttention` and `returnToUser` do is the layer above's, and is written here:
// clear the bit, and then look at what is pending. The way back to a program looks by
// `Exec.mayLeave`, the kernel's own; that it is called with interrupts masked, which stay so
// until the program runs, is the caller's, in core/exec/UserMode.swift, and written here
// too. Each model is bounded by its own threads. Those of two CPUs are of every execution; those of three, of
// the executions within the preemptions said at each.
import Arch
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private var ignored: UInt64 { 1 }
private var real: UInt64 { 2 }

/// A process's signals, as far as a thread of it asks for them, and whoever posts them.
private final class Signals {
    let rig: Rig
    /// What is there for the thread: `ignored`, `real`, or both.
    let pending: Atomic<UInt64>
    /// The process's lock, under which a poster finds the thread.
    let lock: CheckedWorld.Lock

    init(_ rig: Rig, _ initial: UInt64 = 0) {
        self.rig = rig
        pending = rig.model.atomic("pending", initial)
        lock = rig.world.makeLock("process", .object)
    }

    /// PLANTED with `clearsAfter`: the bit is cleared when the look is over.
    func look(clearsAfter: Bool = false) -> Look {
        if !clearsAfter { rig.exec.clearOwnAttention(.signal) }
        if pending.load(ordering: .sequentiallyConsistent) & real != 0 {
            return .interrupted(restart: true)
        }
        if clearsAfter { rig.exec.clearOwnAttention(.signal) }
        return .waitAgain
    }

    /// A step, so that the others may have acted before what a model looks at next, which is
    /// none.
    func giveWay() { _ = pending.load(ordering: .relaxed) }

    func post(_ what: UInt64, to thread: ThreadRef) {
        _ = pending.bitwiseOr(what, ordering: .sequentiallyConsistent)
        var context = Sleepable()
        rig.world.withLock(lock, &context) { spinning in rig.exec.post(.signal, to: thread, &spinning) }
    }
}

/// Sleeps on `object` until its value is not 0, or signals end the wait. `asked` counts how
/// often the condition was.
private func wait(_ rig: Rig, _ object: Object, deadline: UInt64?, asked: inout Int) -> WaitEnd? {
    var context = Sleepable()
    do throws(WaitEnd) {
        let _: Bool = try rig.exec.wait(
            object, &context, reason: waitReason("model"), deadline: deadline, endsFor: .signals
        ) { guarded, _ in
            asked += 1
            return guarded.value.load() != 0 ? true : nil
        }
        return nil
    } catch {
        return error
    }
}

private enum Posts {
    /// One signal that counts.
    case one
    /// One that counts, and before all an ignored one, whose bit the sleeper finds. The two
    /// posted while it sleeps and looks are far too large a case (more than 3,000,000
    /// states); "ignored only" has the waking for one that is ignored.
    case ignoredFirst
    /// One that is ignored, only.
    case ignoredOnly
}

/// A sleeper on CPU 0 and a poster on CPU 1.
private func signalled(_ paths: Paths, _ posts: Posts, deadline: UInt64?, clearsAfter: Bool = false) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let world = rig.world
        // Where a woken thread goes is the model "Switch".
        world.allAreBound = true
        let object = Object(world)
        let signals = Signals(rig, posts == .ignoredFirst ? ignored : 0)
        // The sleeper is the first thread.
        if posts == .ignoredFirst { world.presets["attention#0"] = Attention.signal.rawValue }
        var looks = 0
        world.look = { [unowned signals] in
            looks += 1
            let look = signals.look(clearsAfter: clearsAfter)
            if look == .waitAgain { paths.took("to wait again") }
            return look
        }
        let sleeper = rig.ending("sleeper", bound: 0, runsOn: 0) { [unowned rig] in
            var asked = 0
            switch wait(rig, object, deadline: deadline, asked: &asked) {
            case .interrupted:
                paths.took(asked == 1 ? "saw the bit before it slept" : "interrupted asleep")
                model.expect(posts != .ignoredOnly, "interrupted for a signal that is ignored")
            case .timedOut:
                model.expect(rig.world.now() >= 10, "timed out too early")
                paths.took(looks > 0 ? "timed out after a look" : "timed out")
            case nil:
                model.expect(false, "got what nobody gave")
            }
            expectLeft(rig)
        }
        let idle = rig.idle(0)
        let poster = rig.thread("poster", bound: 1, runsOn: 1) {
            signals.post(posts == .ignoredOnly ? ignored : real, to: sleeper)
        }
        rig.cpu(first: sleeper)
        rig.cpu(first: poster)
        _ = idle
        rig.finish { object.guarded.waiters.isEmptyForEnd(rig, [sleeper]) }
    }
}

/// A sleeper on CPU 0 and a waker on CPU 1, and no signal: the word has a mask.
private func woken(_ paths: Paths) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let object = Object(rig.world)
        rig.world.look = {
            model.expect(false, "asked for without a signal")
            return .waitAgain
        }
        let sleeper = rig.ending("sleeper", runsOn: 0) { [unowned rig] in
            var asked = 0
            let end = wait(rig, object, deadline: nil, asked: &asked)
            model.expect(end == nil, "a wait without signals and deadline has failed")
            if asked > 1 { paths.took("woken with a mask") }
            expectLeft(rig)
        }
        let idle = rig.idle(0)
        let waker = rig.thread("waker", runsOn: 1) { object.set(1) }
        rig.cpu(first: sleeper)
        rig.cpu(first: waker)
        _ = idle
        rig.finish { object.guarded.waiters.isEmptyForEnd(rig, [sleeper]) }
    }
}

/// A waker and a poster for one sleeper.
private func wokenAndSignalled(_ paths: Paths) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        rig.world.allAreBound = true
        let object = Object(rig.world)
        let signals = Signals(rig)
        rig.world.look = { [unowned signals] in signals.look() }
        let sleeper = rig.thread("sleeper", bound: 0, runsOn: 0) { [unowned rig] in
            var asked = 0
            let end = wait(rig, object, deadline: nil, asked: &asked)
            model.expect(end != .timedOut, "timed out without a deadline")
            paths.took(end == nil ? "got it, with a signal about" : "interrupted, with a waker about")
            expectLeft(rig)
        }
        let idle = rig.world.makeThread("idle 0", priority: 255, boundTo: 0, idleOf: 0, mayRemain: { true }) {
            [unowned rig] in rig.exec.idleLoop()
        }
        let waker = rig.thread("waker", bound: 1, runsOn: 1) { object.set(1) }
        let poster = rig.thread("poster", bound: 2, runsOn: 2) { signals.post(real, to: sleeper) }
        rig.cpu(first: sleeper)
        rig.cpu(first: waker)
        rig.cpu(first: poster)
        _ = idle
        rig.finish { object.guarded.waiters.isEmptyForEnd(rig, [sleeper]) }
    }
}

/// A thread that is picked on CPU 0 and leaves to its program, where only an interrupt brings
/// it back, and a poster on CPU 1.
private func leaving(_ paths: Paths) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let signals = Signals(rig)
        // It ends once it has seen the signal, so it may not remain.
        let program = rig.ending("program", bound: nil, queuedOn: 0) { [unowned rig] in
            var isSeen = false
            var cameBack = false
            while !isSeen {
                // The way back to the program: interrupts masked from the look to the leaving.
                // In its program, until an interrupt: turned on and waited for as one.
                func run() {
                    model.idleWait()
                    model.disableInterrupts()
                    cameBack = true
                }
                // PLANTED: interrupts are on again between the look and the leaving.
                let opens = model.mutated("interrupts on after the look")
                let may = rig.world.masked { masked in
                    let may = rig.exec.mayLeave(&masked)
                    if may && !opens { run() }
                    return may
                }
                if may && opens { rig.world.masked { _ in run() } }
                if rig.exec.ownAttention() != .none {
                    isSeen = signals.look() != .waitAgain
                }
            }
            paths.took(cameBack ? "came back for it" : "saw it on the way out")
        }
        let idle = rig.world.makeThread("idle 0", priority: 255, boundTo: 0, runsOn: 0, idleOf: 0, mayRemain: { true }) {
            [unowned rig] in rig.exec.idleLoop()
        }
        let poster = rig.thread("poster", runsOn: 1) { signals.post(real, to: program) }
        rig.cpu(first: idle)
        rig.cpu(first: poster)
        rig.finish { nil }
    }
}

/// A thread waits for a sleep lock that another has, who posts to it meanwhile.
private func awaitsALock(_ paths: Paths) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let world = rig.world
        world.allAreBound = true
        world.presets["sleep lock#0"] = CheckedWorld.ref(1).rawValue
        let gate = Gate(world)
        world.names(sleepLock: 0, Gate.number)
        let signals = Signals(rig)
        world.look = { .waitAgain }
        let waiter = rig.thread("waiter", bound: 0, runsOn: 0) { [unowned rig] in
            var context = Sleepable()
            gate.word.take(rig.world, Gate.number, &context) { _, _, _ in }
            gate.word.release(rig.world, Gate.number, &context)
        }
        let holder = rig.thread("holder", bound: 1, runsOn: 1) { [unowned rig] in
            signals.giveWay()
            if rig.world.isAwaited(Gate.number) { paths.took("posted to one that waits for a lock") }
            signals.post(real, to: waiter)
            var context = Sleepable()
            gate.word.release(rig.world, Gate.number, &context)
        }
        let idle = rig.world.makeThread("idle 0", priority: 255, boundTo: 0, idleOf: 0, mayRemain: { true }) {
            [unowned rig] in rig.exec.idleLoop()
        }
        rig.cpu(first: waiter)
        rig.cpu(first: holder)
        _ = idle
        rig.finish { nil }
    }
}

/// A sleeper that is woken, and then waits for a lock that the waker has, while a poster
/// posts: what the poster saw of the first wait must not end the second.
private func wokenThenAwaitsALock(_ paths: Paths) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let world = rig.world
        world.allAreBound = true
        world.presets["sleep lock#0"] = CheckedWorld.ref(1).rawValue
        let gate = Gate(world)
        world.names(sleepLock: 0, Gate.number)
        let object = Object(world)
        let signals = Signals(rig)
        world.look = { [unowned signals] in signals.look() }
        let sleeper = rig.thread("sleeper", bound: 0, runsOn: 0) { [unowned rig] in
            var asked = 0
            _ = wait(rig, object, deadline: nil, asked: &asked)
            expectLeft(rig)
            var context = Sleepable()
            gate.word.take(rig.world, Gate.number, &context) { _, _, _ in }
            gate.word.release(rig.world, Gate.number, &context)
        }
        let waker = rig.thread("waker", bound: 1, runsOn: 1) { [unowned rig] in
            object.set(1)
            var context = Sleepable()
            gate.word.release(rig.world, Gate.number, &context)
        }
        let poster = rig.thread("poster", bound: 2, runsOn: 2) { [unowned rig] in
            signals.giveWay()
            if rig.world.isListed(sleeper) { paths.took("posted to the first wait") }
            signals.post(real, to: sleeper)
        }
        let idle = rig.world.makeThread("idle 0", priority: 255, boundTo: 0, idleOf: 0, mayRemain: { true }) {
            [unowned rig] in rig.exec.idleLoop()
        }
        rig.cpu(first: sleeper)
        rig.cpu(first: waker)
        rig.cpu(first: poster)
        _ = idle
        rig.finish { nil }
    }
}

private final class Gate {
    static var number: UInt64 { 1000 }
    let word: SleepLockWord<CheckedWorld>
    init(_ world: CheckedWorld) { word = SleepLockWord(world, spins: 0) }
}

@Suite struct AttentionModels {
    @Test func holds() {
        let paths = Paths()
        verify("a signal to a sleeper", nil, signalled(paths, .one, deadline: nil))
        verify("a signal and a timeout", nil, signalled(paths, .one, deadline: 10))
        verify("an ignored signal and then one", nil, signalled(paths, .ignoredFirst, deadline: nil))
        verify("an ignored signal and a timeout", nil, signalled(paths, .ignoredOnly, deadline: 10))
        verify("a wake-up of a wait with a mask", nil, woken(paths))
        verify("a wake-up and a signal", nil, preemptions: 2, wokenAndSignalled(paths))
        verify("a signal to one that leaves", nil, leaving(paths))
        verify("a signal to one that waits for a lock", nil, awaitsALock(paths))
        verify("woken, then waits for a lock", nil, preemptions: 2, wokenThenAwaitsALock(paths))
        #expect(paths.taken.isSuperset(of: [
            "saw the bit before it slept", "interrupted asleep", "timed out", "timed out after a look", "to wait again",
            "woken with a mask", "got it, with a signal about", "interrupted, with a waker about", "came back for it",
            "saw it on the way out", "posted to one that waits for a lock", "posted to the first wait",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        let one = signalled(paths, .one, deadline: nil), timed = signalled(paths, .one, deadline: 10)
        verify("a signal to a sleeper", .deadlock, plant: "bit set after the wait is looked at", shorten: 0, one)
        verify("a signal to a sleeper", .deadlock, plant: "attention looked at before the wait is stored", shorten: 0, one)
        verify("the bit cleared after the look", .deadlock, shorten: 0,
               signalled(paths, .ignoredFirst, deadline: nil, clearsAfter: true))
        verify("a signal to one that leaves", .deadlock, plant: "on cpu looked at first", shorten: 0, leaving(paths))
        verify("a signal to one that leaves", .deadlock, plant: "on cpu stored relaxed", shorten: 0, leaving(paths))
        verify("a signal to one that leaves", .deadlock, plant: "interrupts on after the look", shorten: 0,
               leaving(paths))
        verify("a signal to a sleeper", .assertion, plant: "stays on the list", shorten: 0, one)
        verify("a signal and a timeout", .assertion, plant: "own timer stays armed", shorten: 0, timed)
        verify("woken, then waits for a lock", .assertion, plant: "mask apart from the state", shorten: 0,
               preemptions: 2, wokenThenAwaitsALock(paths))
        verify("a signal to one that waits for a lock", .assertion, plant: "sleep lock waits for signals", shorten: 0,
               awaitsALock(paths))
        verify("a wake-up of a wait with a mask", .deadlock, plant: "waker exchanges the bare waiting", shorten: 0,
               woken(paths))
    }
}
