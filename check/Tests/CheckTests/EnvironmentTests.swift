// SPDX-License-Identifier: BSD-2-Clause
// What a world's surroundings need: ghosts, the walker's view, steps and choices.
import Check
import Testing

struct EnvironmentTests {
    @Test func aGhostIsStateAndRacesWithNothing() {
        // Both orders of the two threads must be explored, though they differ in the ghost only.
        let report = verify("ghost", .assertion) { m in
            let word = m.ghost()
            m.thread {
                m.step("one")
                word.store(word.load() * 10 + 1)
            }
            m.thread {
                m.step("two")
                word.store(word.load() * 10 + 2)
            }
            m.atEnd { word.load() == 12 ? nil : "the other order" }
        }
        #expect(report.why == "the other order")
    }

    @Test func aWalkerMayReadWhatNothingHasPublished() {
        func model(_ fences: Bool) -> (Model) -> Void {
            { m in
                let entry: Atomic<UInt64> = m.atomic("entry", 1)
                let done = m.ghost()
                m.thread {
                    entry.store(0, ordering: .relaxed)
                    if fences { m.fence(.sequentiallyConsistent) }
                    done.store(1)
                    m.expect(entry.walkable(onCPU: 0) == [0], "its own CPU reads the old entry")
                }
                m.thread {
                    m.step("looks")
                    if done.load() == 1 { m.expect(entry.walkable(onCPU: 1) == [0], "a walker reads the old entry") }
                }
            }
        }
        verify("walker, fenced", model(true))
        let report = verify("walker, not fenced", .assertion, model(false))
        #expect(report.why.contains("a walker reads the old entry"))
    }

    @Test func everyChoiceIsTaken() {
        for wrong in 0..<3 {
            verify("choice \(wrong)", .assertion) { m in
                m.thread { m.expect(m.choose(3) != wrong, "chosen") }
            }
        }
        verify("choices") { m in
            m.thread { m.expect(m.choose(3) < 3, "too high") }
        }
    }
}

extension EnvironmentTests {
    @Test func maskingTwiceIsOneStep() {
        func states(_ times: Int) -> Int {
            verify("masked \(times) times") { m in
                let word: Atomic<UInt32> = m.atomic("word")
                m.thread {
                    for _ in 0..<times { m.expect(m.disableInterrupts() == (word.value == 0), "were on") ; word.store(1, ordering: .relaxed) }
                    m.restoreInterrupts(false)
                }
            }.states
        }
        #expect(states(2) == states(1) + 1)
    }
}

extension EnvironmentTests {
    /// With `shorten` 0 the failure is the first that the search met, and its schedule is not
    /// looked for again.
    @Test func aFailureNeedNotBeShortened() {
        let model = { (m: Model) in
            let word = m.ghost()
            m.thread {
                for _ in 0..<3 { m.step("works") }
                word.store(1)
            }
            m.thread {
                m.step("looks")
                m.expect(word.load() == 0, "it was written")
            }
        }
        let short = Checker.check("shortened", model), long = Checker.check("as met", shorten: 0, model)
        #expect(short.failure == .assertion && long.failure == .assertion)
        #expect(short.trace.count <= long.trace.count)
    }

    @Test func aGhostCanBeLookedAt() {
        verify("looked at") { m in
            let word = m.ghost(7)
            m.thread { word.store(word.load() + 1) }
            m.atEnd { word.value == 8 ? nil : "not written" }
        }
    }
}

extension EnvironmentTests {
    /// Two threads whose orders mostly meet again, so that most executions are left halfway.
    private static func meeting(_ m: Model) {
        for _ in 0..<2 {
            m.thread { for _ in 0..<3 { m.step("works") } }
        }
    }

    @Test func everyExecutionIsDroppedOnce() {
        var made = 0, dropped = 0
        let report = Checker.check("dropped") { m in
            made += 1
            m.atDrop { dropped += 1 }
            Self.meeting(m)
        }
        #expect(report.ok && report.finals < report.executions, "\(report)")
        #expect(made == report.executions && dropped == made)
    }

    @Test func aSearchStopsAtItsMemory() {
        let report = Checker.check("large", maxMemory: 1, Self.meeting)
        #expect(report.failure == .tooLarge, "\(report)")
    }
}

extension EnvironmentTests {
    /// Interrupts off and the lock in one step: the handler, which takes the same lock, never
    /// waits for its own CPU, and what both write is seen in turn.
    @Test func aLockThatMasks() {
        verify("lock and mask") { m in
            let lock = m.lock("lock")
            let count: Plain<UInt32> = m.plain("count")
            let add = {
                let wereOn = lock.lockMasking()
                count.store(count.load() + 1)
                lock.unlock()
                m.restoreInterrupts(wereOn)
            }
            let thread = m.thread("one", add)
            m.thread("two", add)
            m.interrupt(on: thread, times: 1, add)
            m.atEnd { count.value == 3 ? nil : "\(count.value) of 3" }
        }
    }

    /// A release with interrupts off and turning them on are no steps, and an interrupt is
    /// still taken right after them.
    @Test func whatOnlyLetsOthersDoMoreIsNoStep() {
        func model(_ look: Bool) -> (Model) -> Void {
            { m in
                let lock = m.lock("lock")
                let taken = m.ghost()
                let thread = m.thread {
                    m.disableInterrupts()
                    lock.lock()
                    lock.unlock()
                    m.enableInterrupts()
                    m.step("after")
                    if look { m.expect(taken.load() == 0, "an interrupt came") }
                }
                m.interrupt(on: thread, times: 1) { taken.store(1) }
            }
        }
        let steps = Checker.check("as met", shorten: 0, model(true))
        #expect(steps.failure == .assertion, "\(steps)")
        // The mask, the lock and the step, with the handler before one of them or after all.
        let report = verify("release and unmask", model(false))
        #expect(report.states <= 10, "\(report)")
    }
}

extension EnvironmentTests {
    /// What is cut off is not judged, and the rest is.
    @Test func anExecutionMayBeCutOff() {
        func model(_ limit: UInt64) -> (Model) -> Void {
            { m in
                let count = m.ghost()
                m.thread {
                    while true {
                        if count.load() == limit { m.prune() }
                        count.store(count.load() + 1)
                        m.step("goes round")
                        if m.choose(2) == 0 { break }
                    }
                }
                m.atEnd { count.value <= limit ? nil : "went on" }
            }
        }
        let report = verify("cut off", model(3))
        #expect(report.pruned == 1 && report.finals > 0, "\(report) \(report.pruned)")
    }
}

extension EnvironmentTests {
    /// A lost update needs one preemption: without any, each thread runs whole.
    @Test func preemptionsCanBeBounded() {
        let model = { (m: Model) in
            let word = m.ghost()
            for name in ["a", "b"] {
                m.thread(name) {
                    m.step("looks")
                    let old = word.load()
                    m.step("writes")
                    word.store(old + 1)
                }
            }
            m.atEnd { word.value == 2 ? nil : "an update was lost" }
        }
        #expect(Checker.check("none", preemptions: 0, model).ok)
        let one = Checker.check("one", preemptions: 1, model)
        #expect(one.failure == .assertion && !one.trace.isEmpty, "\(one)")
    }
}
