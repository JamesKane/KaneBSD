// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Testing

/// The memory of a test's list is not given back.
func emptyRuns() -> MemoryRuns { MemoryRuns(in: .allocate(capacity: MemoryRuns.capacity)) }

@Suite struct MemoryRunsTests {
    private func run(_ page: UInt64, _ pages: UInt64, _ isUsable: Bool = true) -> MemoryRun {
        MemoryRun(start: Address(page * 4096), pages: pages, isUsable: isUsable)
    }

    private func list(_ parts: [MemoryRun]) -> MemoryRuns {
        var runs = emptyRuns()
        for part in parts {
            let isIn = runs.append(part)
            #expect(isIn)
        }
        return runs
    }

    private func all(_ runs: borrowing MemoryRuns) -> [MemoryRun] {
        var parts: [MemoryRun] = []
        for index in 0..<runs.count { parts.append(runs[index]) }
        return parts
    }

    @Test func alikeNeighboursJoin() {
        let parts = all(list([run(1, 2), run(3, 4), run(7, 1, false), run(8, 0), run(9, 1)]))
        #expect(parts == [run(1, 6), run(7, 1, false), run(9, 1)])
    }

    @Test func whatIsTakenStaysInTheList() {
        var runs = list([run(0, 10), run(20, 4)])
        // The higher run is too short for the first. What was taken grows downwards.
        var taken: [UInt64?] = []
        for pages: UInt64 in [5, 3, 1, 5, 1] { taken.append(runs.take(pages: pages).map { $0.rawValue / 4096 }) }
        #expect(taken == [5, 21, 20, 0, nil])
        let parts = all(runs)
        #expect(parts == [run(0, 10, false), run(20, 4, false)])
    }

    @Test func aFullListRefuses() {
        var runs = list((0..<256).map { run($0 * 10, 5) })
        let isIn = runs.append(run(9999, 1))
        let taken = runs.take(pages: 1)
        #expect(!isIn && taken == nil)
        let parts = all(runs)
        #expect(parts.count == 256 && parts[255] == run(2550, 5))
    }
}
