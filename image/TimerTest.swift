// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import Arch
import Core
import KernelFoundation
import Synchronization

// Timers at every boot: on the boot CPU before there are threads, and later on each CPU.
// Interrupts are masked while timers are armed, and on while they are waited for. Nothing fails for being late, only for never coming.

private let fired = Atomic<Int>(0)
private let early = Atomic<Int>(0)
private let outOfOrder = Atomic<Int>(0)
/// Deadlines from here on are to come in order.
private let orderFrom = Atomic<UInt64>(.max)
private let lastInOrder = Atomic<UInt64>(0)
private let latest = Atomic<UInt64>(0)
private let lateSum = Atomic<UInt64>(0)

private struct Alarm: Counted, ~Copyable {
    let references = RefCount()
    let timer: Timer<Ringing>
    /// Its deadline, in nanoseconds since boot.
    let at = Atomic<UInt64>(0)
    let count = Atomic<Int>(0)
    /// How often `fire` arms it again, and how far ahead.
    let again = Atomic<Int>(0)
    let step = Atomic<UInt64>(0)

    init() throws(Errno) { timer = try Timer() }
}

private struct Ringing: TimerBody {
    static func fire(_ alarm: borrowing Alarm, _ context: inout InInterrupt) {
        let time = now().nanoseconds
        let at = alarm.at.load(ordering: .relaxed)
        if time < at {
            early.wrappingAdd(1, ordering: .relaxed)
        } else {
            latest.max(time - at, ordering: .relaxed)
            lateSum.wrappingAdd(time - at, ordering: .relaxed)
        }
        if at >= orderFrom.load(ordering: .relaxed) {
            // Two deadlines within one count of the counter are one to the heap.
            if at + 1000 < lastInOrder.load(ordering: .relaxed) { outOfOrder.wrappingAdd(1, ordering: .relaxed) }
            lastInOrder.store(at, ordering: .relaxed)
        }
        alarm.count.wrappingAdd(1, ordering: .relaxed)
        fired.wrappingAdd(1, ordering: .relaxed)
        if alarm.again.load(ordering: .relaxed) > 0 {
            alarm.again.wrappingSubtract(1, ordering: .relaxed)
            let next = now() + Duration(nanoseconds: alarm.step.load(ordering: .relaxed))
            alarm.at.store(next.nanoseconds, ordering: .relaxed)
            alarm.timer.armAgain(at: next, &context)
        }
    }
}

private var limit: Int { 1000 }

/// Alarms, each held by one reference whose address is kept.
private struct Alarms: ~Copyable {
    private var addresses = InlineArray<8, UInt>(repeating: 0)
    let count: Int

    init?(_ count: Int) {
        precondition(count <= 8)
        self.count = count
        for index in 0..<count {
            guard let address = makeAlarm() else { return nil }
            addresses[index] = address
        }
    }

    func with(_ index: Int, _ body: (borrowing Ref<Alarm>) -> Void) { withAlarm(addresses[index], body) }

    deinit {
        for index in 0..<count { dropAlarm(addresses[index]) }
    }
}

private func makeAlarm() -> UInt? {
    do throws(Errno) {
        guard let alarm = Ref(try Alarm()) else { return nil }
        return alarm.leak()
    } catch {
        return nil
    }
}

private func withAlarm(_ address: UInt, _ body: (borrowing Ref<Alarm>) -> Void) {
    // Sound: from `leak` in `makeAlarm`, and leaked again below.
    let alarm = unsafe Ref<Alarm>(adopting: address)
    body(alarm)
    _ = alarm.leak()
}

/// Its timer must be idle, or this panics.
private func dropAlarm(_ address: UInt) {
    // Sound: from `leak` in `makeAlarm`, and this is the last use.
    _ = unsafe Ref<Alarm>(adopting: address)
}

private func arm(_ alarm: borrowing Ref<Alarm>, at instant: Instant, _ context: inout Sleepable) {
    alarm.object.at.store(instant.nanoseconds, ordering: .relaxed)
    alarm.object.timer.arm(at: instant, for: alarm, &context)
}

private func allow() {
    #if arch(x86_64)
    interrupts_restore(0x200)
    #elseif arch(arm64)
    arm64_interrupts_on()
    #elseif arch(riscv64)
    interrupts_restore(2)
    #endif
}

/// With interrupts on until `count` have fired in all, and then a moment more, in which
/// no further one should. False when they have not come after ten seconds.
private func receive(_ count: Int) -> Bool {
    let end = now() + .seconds(10)
    allow()
    while fired.load(ordering: .relaxed) < count, now() < end { processor_pause() }
    let settled = now() + .milliseconds(30)
    while now() < settled { processor_pause() }
    _ = interrupts_mask()
    return fired.load(ordering: .relaxed) == count
}

private func reset() {
    fired.store(0, ordering: .relaxed)
    early.store(0, ordering: .relaxed)
    outOfOrder.store(0, ordering: .relaxed)
    orderFrom.store(.max, ordering: .relaxed)
    lastInOrder.store(0, ordering: .relaxed)
}

private func isRight() -> Bool { early.load(ordering: .relaxed) == 0 && outOfOrder.load(ordering: .relaxed) == 0 }

private func testClock() -> Bool {
    var last = now()
    let start = last
    while last < start + .milliseconds(10) {
        let next = now()
        if next < last { return false }
        last = next
    }
    return true
}

private func testOrder(_ context: inout Sleepable) -> Bool {
    reset()
    guard let alarms = Alarms(8) else { return false }
    let start = now() + .milliseconds(50)
    orderFrom.store(start.nanoseconds, ordering: .relaxed)
    for index in 0..<8 {
        // 3, 6, 1, 4, 7, 2, 5, 0.
        let place = UInt64((index * 3 + 3) % 8)
        alarms.with(index) { arm($0, at: start + .milliseconds(place * 5), &context) }
    }
    return receive(8) && isRight()
}

/// Armed again by `fire`, a while ahead and then for at once.
private func testAgain(_ step: Duration, _ context: inout Sleepable) -> Bool {
    reset()
    guard let alarms = Alarms(1) else { return false }
    alarms.with(0) {
        $0.object.again.store(19, ordering: .relaxed)
        $0.object.step.store(step.nanoseconds, ordering: .relaxed)
        arm($0, at: now() + step, &context)
    }
    return receive(20) && isRight()
}

private func testStop(_ context: inout Sleepable) -> Bool {
    reset()
    guard let alarms = Alarms(3) else { return false }
    var passed = true
    alarms.with(0) { arm($0, at: now() + .milliseconds(10), &context) }
    alarms.with(1) { arm($0, at: now() + .milliseconds(20), &context) }
    // The first of the heap, and one that is not armed.
    alarms.with(0) { $0.object.timer.stop(&context) }
    alarms.with(2) { $0.object.timer.stop(&context) }
    passed = receive(1) && passed
    alarms.with(0) { passed = $0.object.count.load(ordering: .relaxed) == 0 && passed }
    alarms.with(1) { passed = $0.object.count.load(ordering: .relaxed) == 1 && passed }
    // What was stopped can be armed again.
    alarms.with(0) { arm($0, at: now() + .milliseconds(5), &context) }
    passed = receive(2) && passed
    // Stopping one that has fired does nothing.
    alarms.with(0) { $0.object.timer.stop(&context) }
    return passed && isRight()
}

/// An armed timer is moved: from far ahead to near, and from near to later.
private func testMove(_ context: inout Sleepable) -> Bool {
    reset()
    guard let alarms = Alarms(2) else { return false }
    alarms.with(0) { arm($0, at: now() + .seconds(3600), &context) }
    alarms.with(0) { arm($0, at: now() + .milliseconds(10), &context) }
    alarms.with(1) { arm($0, at: now() + .milliseconds(5), &context) }
    alarms.with(1) { arm($0, at: now() + .milliseconds(30), &context) }
    var passed = receive(2) && isRight()
    // A time that has passed: at once. It is not early, and no order is asked of it.
    alarms.with(0) { arm($0, at: Instant(nanoseconds: 1), &context) }
    passed = receive(3) && passed
    return passed && isRight()
}

/// What another CPU does after it has armed a timer here: the interrupt sets the hardware.
private func testAsked(_ context: inout Sleepable) -> Bool {
    reset()
    guard let alarms = Alarms(1) else { return false }
    alarms.with(0) { arm($0, at: now() + .milliseconds(10), &context) }
    platform.value.setTimer(at: nil)
    platform.value.send(.timers, to: Int(cpuHint()))
    return receive(1) && isRight()
}

/// A thousand at random times, of which every seventh is stopped.
private func testMany(_ context: inout Sleepable) -> Bool {
    reset()
    // Sound: room for `limit` addresses, given back below.
    guard let memory = unsafe memory_allocate(limit * 8, 8) else { return false }
    // Sound: the same.
    let addresses = unsafe memory.bindMemory(to: UInt.self, capacity: limit)
    var made = 0
    while made < limit, let address = makeAlarm() {
        // Sound: inside the memory.
        unsafe addresses[made] = address
        made += 1
    }
    var random = platform.value.now() | 1
    log("  timers: random seed \(random)")
    let start = now() + .milliseconds(500)
    for index in 0..<made {
        random ^= random << 13
        random ^= random >> 7
        random ^= random << 17
        // Sound: written above.
        withAlarm(unsafe addresses[index]) { arm($0, at: start + .microseconds(random % 200_000), &context) }
    }
    // Whatever came due while they were armed is in no order.
    orderFrom.store(max(start, now()).nanoseconds, ordering: .relaxed)
    var stopped = 0
    for index in stride(from: 0, to: made, by: 7) {
        // Sound: written above.
        withAlarm(unsafe addresses[index]) { $0.object.timer.stop(&context) }
        stopped += 1
    }
    latest.store(0, ordering: .relaxed)
    lateSum.store(0, ordering: .relaxed)
    let count = made - stopped
    let came = receive(count)
    var once = true
    for index in 0..<made {
        // Sound: written above.
        withAlarm(unsafe addresses[index]) {
            if $0.object.count.load(ordering: .relaxed) != (index % 7 == 0 ? 0 : 1) { once = false }
        }
    }
    if came {
        log("  timers: \(count) fired, late by \(lateSum.load(ordering: .relaxed) / UInt64(max(count, 1)) / 1000) us on average, \(latest.load(ordering: .relaxed) / 1000) us at most")
        // Sound: written above, each dropped once. All are idle.
        for index in 0..<made { dropAlarm(unsafe addresses[index]) }
    }
    // Sound: from `memory_allocate` with this size.
    unsafe memory_free(memory, limit * 8, 8)
    return made == limit && came && once && isRight()
}

func testTimers(_ context: inout Sleepable) {
    func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
    guard platform.isStarted else { return report("timers", false) }
    report("time does not go back", testClock())
    report("timers fire in order", testOrder(&context))
    report("a timer arms itself again", testAgain(.milliseconds(2), &context))
    report("a timer arms itself for at once", testAgain(.nanoseconds(0), &context))
    report("a timer is stopped", testStop(&context))
    report("an armed timer is moved", testMove(&context))
    report("asked to look at the timers", testAsked(&context))
    report("a thousand timers", testMany(&context))
}

// MARK: On each CPU

private struct Outcome: Counted, ~Copyable {
    let references = RefCount()
    let failures = Atomic<Int>(0)

    func check(_ name: StaticString, _ passed: Bool) {
        if passed { return }
        log("    CPU \(cpuHint()): \(name)")
        failures.wrappingAdd(1, ordering: .relaxed)
    }
}

/// Bound to its CPU, so that all of its timers are in one heap, and fire in order.
private enum Round: ThreadBody {
    static func run(_ outcome: consuming Ref<Outcome>, _ context: inout Sleepable) {
        _ = interrupts_mask()
        outcome.object.check("time goes back", testClock())
        outcome.object.check("timers fire out of order", testOrder(&context))
        outcome.object.check("a timer that arms itself again", testAgain(.milliseconds(2), &context))
        outcome.object.check("a timer that arms itself for at once", testAgain(.nanoseconds(0), &context))
        outcome.object.check("a timer that is stopped", testStop(&context))
        outcome.object.check("an armed timer that is moved", testMove(&context))
        outcome.object.check("asked to look at the timers", testAsked(&context))
        // It takes most of a second, so it is for one CPU, and not the boot CPU again.
        if Int(cpuHint()) == usableCpu(usableCpus() - 1) {
            outcome.object.check("a thousand timers", testMany(&context))
        }
        allow()
    }
}

/// One CPU after another, since the tests count in the same words.
func testTimersOnEachCpu(_ context: inout Sleepable) {
    guard let outcome = Ref(Outcome()) else { panic("no memory") }
    for index in 0..<usableCpus() {
        let cpu = usableCpu(index)
        do throws(Errno) {
            try spawn(Round.self, outcome.share(), ThreadName("timers", cpu), priority: 120, on: .cpu(cpu), &context)
                .join(&context)
        } catch {
            panic("no thread for the test of timers: \(error)")
        }
    }
    let passed = outcome.object.failures.load(ordering: .relaxed) == 0
    log("  test timers on each of \(usableCpus()) CPUs: \(passed ? "passed" : "FAILED")")
}
