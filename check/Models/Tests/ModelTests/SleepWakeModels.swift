// SPDX-License-Identifier: BSD-2-Clause
// The model "Sleep and wake" of docs/lld/threads.md, Tests: `Exec.wait`, `WaitQueue`, the
// thread's own timer and `timeOut`.
//
// Each model is bounded by its own threads: every order of their steps, every value a load
// may read, and a timer that fires at any step after it is set, on a clock that only timers
// move. CPU 1 has no idle thread, so no sleeper moves to it: that is "Switch".
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
import Testing

private enum Look {
    case exec
    /// PLANTED: the condition is looked at in a section of its own, and not again by the one
    /// that joins the list.
    case early
    /// PLANTED, a copy of `Exec.wait` without a deadline, with one step changed: the lock is
    /// released between looking and joining the list.
    case released
}

private func sleep(_ rig: Rig, _ object: Object, _ look: Look, deadline: UInt64?) -> Bool {
    let world = rig.world
    var context = Sleepable()
    switch look {
    case .exec:
        return object.waitUntilSet(deadline: deadline)
    case .early:
        var seen: Bool? = object.withLock { guarded, _ in guarded.value.load() != 0 }
        do throws(Errno) {
            let _: Bool = try rig.exec.wait(object, &context, reason: 0, deadline: nil) { guarded, _ in
                // CHANGED: the first time, what was seen before.
                let isSet = seen ?? (guarded.value.load() != 0)
                seen = nil
                return isSet ? true : nil
            }
            return true
        } catch {
            return false
        }
    case .released:
        let me = world.currentThread()
        while true {
            world[me].wait.store(WaitState.none.rawValue, .relaxed)
            if object.withLock({ guarded, _ in guarded.value.load() != 0 }) { return true }
            // CHANGED: the lock was released here.
            world.masked { masked in
                object.withLock(&masked) { guarded, _ in
                    world[me].wait.store(WaitState.waiting.rawValue, .relaxed)
                    world[me].state.store(ThreadState.waiting.rawValue, .relaxed)
                    guarded.waiters.append(world, me)
                }
                rig.exec.reschedule(.block, &masked)
            }
        }
    }
}

/// One sleeper, a waker and, with `deadline`, a timeout.
private func oneSleeper(_ paths: Paths, look: Look = .exec, deadline: UInt64? = 10) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let object = Object(rig.world)
        let sleeper = rig.ending("sleeper", runsOn: 0) { [unowned rig] in
            if sleep(rig, object, look, deadline: deadline) {
                model.expect(object.withLock { guarded, _ in guarded.value.load() == 1 }, "woken, and nothing is there")
                paths.took("got it")
            } else {
                model.expect(rig.world.now() >= 10, "timed out too early")
                paths.took("timed out")
            }
            expectLeft(rig)
        }
        let idle = rig.idle(0)
        let waker = rig.thread("waker", runsOn: 1) {
            object.withLock { guarded, spinning in
                guarded.value.store(1)
                if rig.world.isListed(sleeper) {
                    let waited = rig.world.waitState(sleeper)
                    if waited == WaitState.timedOut.rawValue { paths.took("the waker finds one that timed out") }
                    if waited == WaitState.waiting.rawValue { paths.took("the waker finds it asleep") }
                }
                guarded.waiters.wakeOne(rig.world, &spinning)
            }
        }
        rig.cpu(first: sleeper)
        rig.cpu(first: waker)
        _ = idle
        rig.finish {
            object.guarded.waiters.isEmptyForEnd(rig, [sleeper])
        }
    }
}

extension WaitQueue where W == CheckedWorld {
    /// At the end: none of them is on a list or has a timer.
    func isEmptyForEnd(_ rig: Rig, _ threads: [ThreadRef]) -> String? {
        for thread in threads {
            if rig.world.isListed(thread) { return "a thread is left on a wait list" }
            if rig.world.isArmed(TimerRef(of: thread)) { return "a thread's timer is left armed" }
        }
        return nil
    }
}

/// Two sleepers and one thing for them, with one wake-up. The better one has CPU 0 first,
/// and the other is in its queue.
private func twoSleepers(_ paths: Paths) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let object = Object(rig.world)
        let takes = model.ghost()
        func body(_ rig: Rig) {
            var context = Sleepable()
            do throws(Errno) {
                let _: Bool = try rig.exec.wait(object, &context, reason: 0, deadline: nil) { guarded, _ in
                    if guarded.value.load() == 0 { return nil }
                    guarded.value.store(0)
                    return true
                }
            } catch {
                model.expect(false, "timed out without a deadline")
            }
            takes.store(takes.load() + 1)
            expectLeft(rig)
        }
        let ended = model.ghost()
        let better = rig.thread("better", priority: 100, runsOn: 0, mayRemain: { true }) { [unowned rig] in
            body(rig)
            ended.store(1)
            rig.exit()
        }
        let worse = rig.thread("worse", priority: 120, queuedOn: 0, mayRemain: { true }) { [unowned rig] in
            body(rig)
            rig.exit()
        }
        let idle = rig.idle(0)
        let waker = rig.thread("waker", runsOn: 1) {
            object.withLock { guarded, spinning in
                let both = rig.world.isListed(better) && rig.world.isListed(worse)
                let one = !both && (rig.world.isListed(better) || rig.world.isListed(worse))
                guarded.value.store(1)
                guarded.waiters.wakeOne(rig.world, &spinning)
                if both {
                    paths.took("both asleep")
                    model.expect(!rig.world.isListed(better) && rig.world.isListed(worse), "not the best was woken")
                } else if one {
                    paths.took("one asleep")
                }
            }
        }
        rig.cpu(first: better)
        rig.cpu(first: waker)
        _ = idle
        rig.finish {
            if takes.load() != 1 { return "one thing was there, and \(takes.load()) took it" }
            let left = ended.load() != 0 ? worse : better
            if !rig.world.isListed(left) || rig.world.waitState(left) != WaitState.waiting.rawValue {
                return "the one without should sleep on"
            }
            if ended.load() == 0 { paths.took("the worse one took it") }
            return nil
        }
    }
}

/// A sleeper that is woken for nothing and sleeps again. Without `deadline` it is then woken
/// for good. With one, it sleeps again with the same, and only the timer wakes it: both at
/// once is far too large a case. What is given up is a second wake-up that races the timer
/// armed for the second time, which "one sleeper and a timeout" has with the first.
private func sleepsAgain(_ paths: Paths, deadline: UInt64?) -> (Model) -> Void {
    { model in
        let rig = Rig(model)
        let object = Object(rig.world)
        let looks = model.ghost()
        let sleeper = rig.ending("sleeper", runsOn: 0) { [unowned rig] in
            var context = Sleepable()
            var count = 0
            do throws(Errno) {
                let _: Bool = try rig.exec.wait(object, &context, reason: 0, deadline: deadline) { guarded, _ in
                    count += 1
                    return guarded.value.load() != 0 ? true : nil
                }
                if count > 2 { paths.took("slept twice, and got it") }
            } catch {
                model.expect(rig.world.now() >= 10, "timed out too early")
                if count > 1 { paths.took("woken for nothing, then timed out") }
            }
            looks.store(UInt64(count))
            expectLeft(rig)
        }
        let idle = rig.idle(0)
        let waker = rig.thread("waker", runsOn: 1) {
            object.withLock { guarded, spinning in _ = guarded.waiters.wakeOne(rig.world, &spinning) }
            if deadline == nil { object.set(1) }
        }
        rig.cpu(first: sleeper)
        rig.cpu(first: waker)
        _ = idle
        rig.finish { object.guarded.waiters.isEmptyForEnd(rig, [sleeper]) }
    }
}

@Suite struct SleepWakeModels {
    @Test func holds() {
        let paths = Paths()
        verify("one sleeper and a timeout", nil, oneSleeper(paths))
        verify("one sleeper", nil, oneSleeper(paths, deadline: nil))
        verify("two sleepers", nil, twoSleepers(paths))
        verify("sleeps again", nil, sleepsAgain(paths, deadline: nil))
        verify("sleeps again, with a deadline", nil, sleepsAgain(paths, deadline: 10))
        #expect(paths.taken.isSuperset(of: [
            "got it", "timed out", "the waker finds it asleep", "the waker finds one that timed out", "both asleep",
            "one asleep", "slept twice, and got it", "woken for nothing, then timed out",
        ]), "\(paths.taken)")
    }

    @Test func plantedBugsAreFound() {
        let paths = Paths()
        verify("condition looked at before the lock", .deadlock, shorten: 0, oneSleeper(paths, look: .early, deadline: nil))
        verify("lock released before joining", .deadlock, shorten: 0, oneSleeper(paths, look: .released, deadline: nil))
        verify("one sleeper and a timeout", .assertion, plant: "both wake", shorten: 0, oneSleeper(paths))
        verify("one sleeper and a timeout", .assertion, plant: "stays on the list", shorten: 0, oneSleeper(paths))
        verify("one sleeper and a timeout", .assertion, plant: "own timer stays armed", shorten: 0, oneSleeper(paths))
    }
}
