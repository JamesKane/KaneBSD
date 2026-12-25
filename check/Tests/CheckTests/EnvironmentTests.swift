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
