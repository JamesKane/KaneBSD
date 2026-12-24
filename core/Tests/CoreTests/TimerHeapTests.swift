// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation
import Testing

@Suite struct TimerHeapTests {
    /// Against an array, with threads' timers among the others.
    @Test(arguments: [3, 40, 300]) func agreesWithAnArray(_ limit: Int) {
        let world = HostWorld()
        let heap = TimerHeap(world)
        var random = SystemRandomNumberGenerator()
        var idle = (0..<limit).map { $0 % 4 == 0 ? TimerRef(of: world.addThread()) : world.addTimer() }
        var armed: [(timer: TimerRef, at: UInt64)] = []
        var isRight = true
        for _ in 0..<20_000 {
            switch Int.random(in: 0..<5, using: &random) {
            case 0, 1:
                guard let timer = idle.popLast() else { continue }
                let at = UInt64.random(in: 0..<1000, using: &random)
                heap.insert(world, timer, at: at)
                armed.append((timer, at))
            case 2:
                guard !armed.isEmpty else { continue }
                let (timer, _) = armed.remove(at: Int.random(in: 0..<armed.count, using: &random))
                heap.remove(world, timer)
                idle.insert(timer, at: 0)
            case 3:
                let now = UInt64.random(in: 0..<300, using: &random)
                let earliest = armed.map(\.at).min()
                if let due = heap.takeDue(world, now: now) {
                    guard let place = armed.firstIndex(where: { $0.timer == due }) else { isRight = false; break }
                    if armed[place].at != earliest || armed[place].at > now { isRight = false }
                    armed.remove(at: place)
                    idle.insert(due, at: 0)
                } else if let earliest, earliest <= now {
                    isRight = false
                }
            default:
                if heap.firstDeadline(world) != armed.map(\.at).min() { isRight = false }
            }
        }
        #expect(isRight)
        // All of them come out in order.
        var last: UInt64 = 0
        var count = 0
        while let due = heap.takeDue(world, now: .max) {
            let at = world[due].deadline.load()
            if at < last || world[due].isArmed.load() != 0 { isRight = false }
            last = at
            count += 1
        }
        #expect(isRight && count == armed.count)
    }

    @Test func aThreadsTimerIsItsFirstField() {
        let world = HostWorld()
        let thread = world.addThread()
        world[TimerRef(of: thread)].deadline.store(77)
        #expect(world[thread].timer.deadline.load() == 77 && TimerRef(of: thread).thread == thread)
        #expect(world.addTimer().thread == nil)
    }
}
