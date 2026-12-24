// SPDX-License-Identifier: BSD-2-Clause
// Threads apart from CPUs, preemption and the wait for an interrupt.
import Check
import Testing

/// Two CPUs and three threads. `a` leaves CPU 0 to `c`, which says that `a` is
/// free. `b`, on CPU 1, then goes on with `a`, which in the end goes back to `b`.
private func handover(_ m: Model) {
    let work: Plain<UInt32> = m.plain("work")
    let free: Atomic<UInt32> = m.atomic("free")
    let a = 0, b = 1, c = 2
    _ = m.stoppedThread("a") {
        var steps = 1
        work.store(1)
        if m.mutated("free too soon") { free.store(1, ordering: .releasing) }
        let left = { m.switchTo(c) }()
        // Its own variables came with it.
        steps += 1
        m.expect(steps == 2 && left == b && m.currentCPU() == 1 && m.currentThread() == a, "not where it should be")
        m.expect(work.load() == 2, "the work is not done")
        m.exit(to: b)
    }
    _ = m.stoppedThread("b") {
        if !m.mutated("no wait") { free.wait(ordering: .acquiring) { $0 == 1 } }
        m.switchTo(m.mutated("the ended one") ? c : a)
    }
    _ = m.stoppedThread("c") {
        // On the CPU that `a` was on: nothing to synchronise.
        m.expect(m.switchedFrom() == a, "who was left")
        work.store(work.load() + 1)
        if !m.mutated("free too soon"), !m.mutated("never free") {
            free.store(1, ordering: m.mutated("relaxed") ? .relaxed : .releasing)
        }
    }
    m.makeCPU(first: a)
    m.makeCPU(first: b)
}

/// `onCpu` in miniature. `t` leaves CPU 0 to `next`, which says so. CPU 1 goes
/// on with `t`.
private func onCpu(_ m: Model) {
    let onCpu: Atomic<UInt32> = m.atomic("onCpu", 1)
    let t = 0, next = 1, other = 2
    _ = m.stoppedThread("t") {
        if m.mutated("cleared before the switch") { onCpu.store(0, ordering: .releasing) }
        m.switchTo(next)
        m.exit(to: other)
    }
    _ = m.stoppedThread("next") {
        if !m.mutated("cleared before the switch") {
            onCpu.store(0, ordering: m.mutated("stored relaxed") ? .relaxed : .releasing)
        }
    }
    _ = m.stoppedThread("other") {
        if !m.mutated("not looked at") { onCpu.wait(ordering: .acquiring) { $0 == 0 } }
        m.switchTo(t)
    }
    m.makeCPU(first: t)
    m.makeCPU(first: other)
}

/// A thread writes, moves to another CPU, and reads what it wrote.
private func moved(atomic: Bool) -> (Model) -> Void {
    { m in
        let plain: Plain<UInt32> = m.plain("plain")
        let word: Atomic<UInt32> = m.atomic("word")
        let free: Atomic<UInt32> = m.atomic("free")
        let t = 0, next = 1, other = 2
        _ = m.stoppedThread("t") {
            if atomic { word.store(1, ordering: .relaxed) } else { plain.store(1) }
            m.switchTo(next)
            m.expect((atomic ? word.load(ordering: .relaxed) : plain.load()) == 1, "its own write is gone")
            m.exit(to: other)
        }
        _ = m.stoppedThread("next") {
            free.store(1, ordering: m.mutated("relaxed store") ? .relaxed : .releasing)
        }
        _ = m.stoppedThread("other") {
            free.wait(ordering: m.mutated("relaxed load") ? .relaxed : .acquiring) { $0 == 1 }
            m.switchTo(t)
        }
        m.makeCPU(first: t)
        m.makeCPU(first: other)
    }
}

/// A thread counts on its own CPU, and CPU 0 may preempt it: CPU 1 then takes it.
private func cpuNumber(_ m: Model) {
    let counts: [Plain<UInt32>] = [m.plain("count 0"), m.plain("count 1")]
    // 1: preempted, and free to take. 2: never preempted.
    let free: Atomic<UInt32> = m.atomic("free")
    let t = 0, next = 1, other = 2
    _ = m.stoppedThread("t") {
        let wereOn = m.mutated("not pinned") ? true : m.disableInterrupts()
        let cpu = m.currentCPU()
        counts[cpu].store(counts[cpu].load() + 1)
        m.expect(m.currentCPU() == cpu, "used the count of CPU \(cpu) on another")
        m.restoreInterrupts(wereOn)
        m.disableInterrupts()
        if m.currentCPU() == 1 { m.exit(to: other) }
        free.store(2, ordering: .releasing)
    }
    _ = m.stoppedThread("next", mayRemain: { free.value == 2 }) {
        free.store(1, ordering: .releasing)
    }
    _ = m.stoppedThread("other") {
        if free.wait(ordering: .acquiring, until: { $0 != 0 }) == 1 { m.switchTo(t) }
    }
    m.makeCPU(first: t)
    m.makeCPU(first: other)
    m.interrupt(onCPU: 0, times: 1) {}
    m.afterInterrupt { if m.currentThread() == t { m.switchTo(next) } }
    m.atEnd { counts[0].value + counts[1].value == 1 ? nil : "a count is lost" }
}

/// Two threads of one CPU count in one place. The interrupt preempts the first.
private func oneCount(_ m: Model) {
    let count: Plain<UInt32> = m.plain("count")
    let ran: Plain<UInt32> = m.plain("ran")
    let a = 0, b = 1
    _ = m.stoppedThread("a") {
        let wereOn = m.mutated("not masked") ? true : m.disableInterrupts()
        count.store(count.load() + 1)
        m.restoreInterrupts(wereOn)
        m.disableInterrupts()
        if ran.load() == 0 { m.switchTo(b) }
    }
    _ = m.stoppedThread("b") {
        count.store(count.load() + 1)
        ran.store(1)
        m.exit(to: a)
    }
    m.makeCPU(first: a)
    m.interrupt(on: a, times: 1) {}
    m.afterInterrupt { if ran.load() == 0 { m.switchTo(b) } }
    m.atEnd { count.value == 2 ? nil : "the count is \(count.value)" }
}

/// An idle CPU that is given work as it goes to sleep.
private func idleCPU(_ m: Model) {
    let work: Atomic<UInt32> = m.atomic("work")
    let idle = 1
    m.thread("waker") {
        work.store(1, ordering: .releasing)
        m.sendInterrupt(to: idle)
    }
    m.thread("idle") {
        let looks = !m.mutated("queue not looked at")
        while true {
            m.disableInterrupts()
            if looks, work.load(ordering: .acquiring) == 1 { break }
            if m.mutated("two steps") {
                m.enableInterrupts()
                m.waitForInterrupt()
            } else {
                m.idleWait()
            }
            if !looks, work.load(ordering: .acquiring) == 1 { break }
        }
    }
    m.interrupt(on: idle) {}
}

/// All three: an idle thread waits, is woken, and switches to a worker that ends
/// by switching back. The idle thread never ends.
private func scheduler(_ m: Model) {
    let ready: Atomic<UInt32> = m.atomic("ready")
    let done: Atomic<UInt32> = m.atomic("done")
    let idle = 1, worker = 2, cpu1 = 1
    m.thread("waker") {
        ready.store(1, ordering: .releasing)
        m.sendInterrupt(toCPU: cpu1)
    }
    _ = m.stoppedThread("idle", mayRemain: { done.value == 1 }) {
        while true {
            m.disableInterrupts()
            if ready.exchange(0, ordering: .acquiring) == 1 {
                m.switchTo(worker)
            } else if m.mutated("two steps") {
                m.enableInterrupts()
                m.waitForInterrupt()
            } else {
                m.idleWait()
            }
        }
    }
    _ = m.stoppedThread("worker") {
        done.store(1, ordering: .relaxed)
        m.exit(to: idle)
    }
    m.makeCPU(first: idle)
    m.interrupt(onCPU: cpu1) {}
}

/// The idle thread looks for nothing: the hook takes it off the CPU, from inside
/// its wait.
private func preemptedIdle(_ m: Model) {
    let done: Atomic<UInt32> = m.atomic("done")
    let wanted: Plain<UInt32> = m.plain("wanted")
    let idle = 0, worker = 1
    _ = m.stoppedThread("idle", mayRemain: { done.value == 1 }) {
        while true { m.idleWait() }
    }
    _ = m.stoppedThread("worker") {
        done.store(1, ordering: .relaxed)
        m.exit(to: idle)
    }
    m.makeCPU(first: idle)
    m.interrupt(onCPU: 0, times: 1) { wanted.store(1) }
    m.afterInterrupt {
        if !m.mutated("no preemption"), wanted.load() == 1 {
            wanted.store(0)
            m.switchTo(worker)
        }
    }
}

struct SwitchTests {
    @Test func threadsHandOverBySwitching() {
        verify("handover", handover)
        verify("handover, free too soon", .badSwitch, plant: Plant(["free too soon"]), handover)
        verify("handover, no wait", .badSwitch, plant: Plant(["no wait"]), handover)
        verify("handover, to the ended one", .badSwitch, plant: Plant(["the ended one"]), handover)
        verify("handover, relaxed", .race, plant: Plant(["relaxed"]), handover)
        let lost = verify("handover, never free", .deadlock, plant: Plant(["never free"]), handover)
        #expect(lost.why.contains("T0 a was switched away and never went on"))
    }

    @Test func onCpuProtocol() {
        verify("onCpu", onCpu)
        let early = verify("onCpu cleared before the switch", .badSwitch, plant: Plant(["cleared before the switch"]), onCpu)
        #expect(early.why.contains("switches to T0 t, which still runs on CPU 0"))
        let unordered = verify("onCpu stored relaxed", .race, plant: Plant(["stored relaxed"]), onCpu)
        #expect(unordered.why.contains("nothing orders that after the switch away from it on CPU 0"))
        verify("onCpu not looked at", .badSwitch, plant: Plant(["not looked at"]), onCpu)
        verify("onCpu, next does not release", .race, plant: Plant(weakened: [1: [.release]]), onCpu)
        verify("onCpu, other does not acquire", .race, plant: Plant(weakened: [2: [.acquire]]), onCpu)
    }

    @Test func aMovedThreadSeesWhatItsCPUHasSeen() {
        verify("moved, plain", moved(atomic: false))
        verify("moved, atomic", moved(atomic: true))
        for plant in ["relaxed store", "relaxed load"] {
            verify("moved, plain, \(plant)", .race, plant: Plant([plant]), moved(atomic: false))
            verify("moved, atomic, \(plant)", .race, plant: Plant([plant]), moved(atomic: true))
        }
    }

    @Test func preemption() {
        verify("CPU number", cpuNumber)
        let stale = verify("CPU number, not pinned", .assertion, plant: Plant(["not pinned"]), cpuNumber)
        #expect(stale.why.contains("used the count of CPU 0 on another"))
        verify("one count", oneCount)
        verify("one count, not masked", .assertion, plant: Plant(["not masked"]), oneCount)
    }

    @Test func idleWait() {
        verify("idle CPU", idleCPU)
        verify("idle CPU, two steps", .deadlock, plant: Plant(["two steps"]), idleCPU)
        verify("idle CPU, queue not looked at", .deadlock, plant: Plant(["queue not looked at"]), idleCPU)
        verify("scheduler", scheduler)
        let lost = verify("scheduler, two steps", .deadlock, plant: Plant(["two steps"]), scheduler)
        #expect(lost.why.contains("T1 idle waits for an interrupt that does not come"))
        verify("preempted idle", preemptedIdle)
        verify("preempted idle, no preemption", .deadlock, plant: Plant(["no preemption"]), preemptedIdle)
    }

    @Test func pendingInterruptEndsTheWait() {
        verify("pending before the wait") { m in
            var taken = false
            let t = 0
            m.thread {
                m.disableInterrupts()
                m.sendInterrupt(to: t)
                m.idleWait()
                m.expect(taken, "the handler has not run")
                m.expect(m.disableInterrupts(), "interrupts are off after the wait")
            }
            m.interrupt(on: t) { taken = true }
        }
    }

    /// `t` leaves a CPU that has no handler, with interrupts on. It must have
    /// them on where it goes on.
    @Test func interruptsGoWithTheThread() {
        verify("interrupts go with the thread") { m in
            let free: Atomic<UInt32> = m.atomic("free")
            let taken: Atomic<UInt32> = m.atomic("taken")
            let t = 0, next = 1, other = 2
            _ = m.stoppedThread("t") {
                m.switchTo(next)
                m.sendInterrupt(toCPU: 1)
                taken.wait(ordering: .acquiring) { $0 == 1 }
                m.disableInterrupts()
                m.exit(to: other)
            }
            _ = m.stoppedThread("next") { free.store(1, ordering: .releasing) }
            _ = m.stoppedThread("other") {
                m.disableInterrupts()
                free.wait(ordering: .acquiring) { $0 == 1 }
                m.switchTo(t)
            }
            m.makeCPU(first: t)
            m.makeCPU(first: other)
            m.interrupt(onCPU: 1) { taken.store(1, ordering: .releasing) }
        }
    }

    @Test func theHookRunsMasked() {
        verify("masked in the hook") { m in
            let t = 0
            m.thread {
                m.fence(.sequentiallyConsistent)
                m.expect(m.disableInterrupts(), "interrupts are not as they were")
            }
            m.interrupt(on: t, times: 1) {}
            m.afterInterrupt {
                m.expect(!m.disableInterrupts(), "interrupts are on in the hook")
                m.restoreInterrupts(false)
            }
        }
    }

    @Test func whatMayNotBeDone() {
        /// One thread and a second to switch to, with a handler on the CPU.
        func model(_ handler: @escaping (Model) -> Void, hook: @escaping (Model) -> Void = { _ in },
                   _ body: @escaping (Model) -> Void = { _ in }) -> (Model) -> Void {
            { m in
                _ = m.stoppedThread("a") { body(m) }
                _ = m.stoppedThread("b", mayRemain: { true }) {}
                m.makeCPU(first: 0)
                m.interrupt(onCPU: 0, times: 1) { handler(m) }
                m.afterInterrupt { hook(m) }
            }
        }
        verify("a handler switches", .misuse, model({ $0.switchTo(1) }, { $0.fence(.sequentiallyConsistent) }))
        verify("a handler waits", .misuse, model({ $0.idleWait() }, { $0.fence(.sequentiallyConsistent) }))
        verify("the hook turns interrupts on", .misuse,
               model({ _ in }, hook: { $0.enableInterrupts() }, { $0.fence(.sequentiallyConsistent) }))
        verify("a switch with interrupts on", .misuse, model({ _ in }, { $0.switchTo(1) }))
        verify("a switch to itself", .badSwitch, model({ _ in }, {
            $0.disableInterrupts()
            $0.switchTo(0)
        }))
        verify("a thread that never runs", .deadlock) { m in
            _ = m.stoppedThread("a") {}
            _ = m.stoppedThread("b") {}
            m.makeCPU(first: 0)
        }
    }
}
