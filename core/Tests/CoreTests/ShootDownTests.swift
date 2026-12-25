// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Testing

/// One thread that plays every CPU: a word is a variable, and an interrupt is delivered when
/// someone waits. It shows who is asked what, and nothing of the order of memory.
private final class Machine {
    var current = 0
    var interrupts: [Int] = []
    var sent: [Int] = []
    /// Interrupts to this CPU get lost: its controller does not work yet.
    var deaf: Int?
    /// What each CPU forgot: nil is everything.
    var forgot: [[PageRange?]] = Array(repeating: [], count: 8)
    var othersAsked: [(PageRange, CpuSet)] = []
    var mode = RemoteInvalidation.interrupts
    /// What happens when a CPU waits and the answer is not there.
    var progress: () -> Void = {}
}

private final class Box {
    var value: UInt64
    init(_ value: UInt64) { self.value = value }
}

private struct SimpleWorld: MemoryWorld {
    let machine: Machine

    struct Word: AtomicWord {
        let box: Box
        func load(_ order: LoadOrder) -> UInt64 { box.value }
        func store(_ value: UInt64, _ order: StoreOrder) { box.value = value }
        private func update(_ change: (UInt64) -> UInt64) -> UInt64 {
            let old = box.value
            box.value = change(old)
            return old
        }
        func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { update { _ in value } }
        func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 &+ value } }
        func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 &- value } }
        func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 | bits } }
        func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { update { $0 & bits } }
        func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
            if box.value != expected { return false }
            box.value = value
            return true
        }
    }
    struct Plain: PlainWord {
        let box: Box
        func load() -> UInt64 { box.value }
        func store(_ value: UInt64) { box.value = value }
    }
    struct Lock {}

    func makeWord(_ name: StaticString, _ value: UInt64) -> Word { Word(box: Box(value)) }
    func makePlain(_ name: StaticString, _ value: UInt64) -> Plain { Plain(box: Box(value)) }
    func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock { Lock() }
    func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        var spinning = Spinning()
        return body(&spinning)
    }
    func masked<R>(_ body: (inout Masked) -> R) -> R { withInterruptsMasked { (masked: inout Masked) in body(&masked) } }
    func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R {
        var pinned = Pinned()
        return body(&pinned)
    }
    func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int { machine.current }
    func cpuHint() -> Int { machine.current }
    func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool) {
        var rounds = 0
        while !isDone(word.box.value) {
            machine.progress()
            rounds += 1
            precondition(rounds < 100, "nobody answers")
        }
    }
    func fence() {}
    func interrupt(_ cpu: Int, _ kind: InterCpu) {
        precondition(kind == .shootDown)
        machine.sent.append(cpu)
        if machine.deaf != cpu { machine.interrupts.append(cpu) }
    }

    func invalidateHere(_ range: PageRange) { machine.forgot[machine.current].append(range) }
    func invalidateHere() { machine.forgot[machine.current].append(nil) }
    var remoteInvalidation: RemoteInvalidation { machine.mode }
    func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) { machine.othersAsked.append((range, cpus)) }
    func invalidateUserHere(_ start: UInt64, pages: Int) {}
    func invalidateUserOthers(_ start: UInt64, pages: Int, _ cpus: CpuSet) {}
    func hasUserRoot(_ root: UInt64) -> Bool { false }
    func load(_ magazine: Magazine, _ word: Int) -> UInt64 { 0 }
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) {}
}

/// Eight CPUs, of which those in `on` have joined.
private final class Harness {
    let machine = Machine()
    let states = UnsafeMutablePointer<ShootDownCpu<SimpleWorld>>.allocate(capacity: 8)
    let protocolUnderTest: ShootDown<SimpleWorld>

    init(on: [Int]) {
        protocolUnderTest = ShootDown(SimpleWorld(machine: machine), states: states, count: 8, second: 1, clock: { 0 })
        machine.progress = { [unowned self] in deliver() }
        for cpu in on { join(cpu) }
        machine.forgot = Array(repeating: [], count: 8)
    }

    deinit {
        states.deinitialize(count: 8)
        states.deallocate()
    }

    private func on<R>(_ cpu: Int, _ body: () -> R) -> R {
        let previous = machine.current
        machine.current = cpu
        defer { machine.current = previous }
        return body()
    }

    func join(_ cpu: Int) {
        on(cpu) {
            var context = InInterrupt()
            protocolUnderTest.join(&context)
        }
    }

    /// The oldest interrupt that is pending.
    func deliver() {
        guard !machine.interrupts.isEmpty else { return }
        on(machine.interrupts.removeFirst()) {
            var context = InInterrupt()
            protocolUnderTest.answer(&context)
        }
    }

    func shootDown(_ range: PageRange, from cpu: Int) {
        on(cpu) {
            var context = Sleepable()
            protocolUnderTest.shootDown(range, &context)
        }
    }

    var cpusOn: [UInt32] {
        var found: [UInt32] = []
        protocolUnderTest.cpusOn.forEach { found.append($0) }
        return found
    }
}

private func range(_ page: UInt64, _ pages: Int = 1) -> PageRange {
    PageRange(start: Address(0xffff_f000_0000_0000 + page * 4096), pages: pages)
}

@Suite struct ShootDownTests {
    @Test func everyOtherCpuThatIsOnAnswers() {
        let harness = Harness(on: [0, 1, 2, 5])
        #expect(harness.cpusOn == [0, 1, 2, 5])
        harness.shootDown(range(1, 3), from: 2)
        #expect(harness.machine.sent == [0, 1, 5])
        for cpu in 0..<8 { #expect(harness.machine.forgot[cpu] == ([0, 1, 2, 5].contains(cpu) ? [range(1, 3)] : [])) }
        // And again, with the same words.
        harness.shootDown(range(9), from: 0)
        #expect(harness.machine.sent == [0, 1, 5, 1, 2, 5])
        #expect(harness.machine.forgot[5] == [range(1, 3), range(9)])
    }

    @Test func aloneNobodyIsAsked() {
        let harness = Harness(on: [0])
        harness.shootDown(range(1), from: 0)
        #expect(harness.machine.sent.isEmpty && harness.machine.forgot[0] == [range(1)])
    }

    /// While the others are stopped, by a panic or the debugger, they would not answer.
    @Test(arguments: [RemoteInvalidation.interrupts, .direct]) func whileTheOthersAreStopped(_ mode: RemoteInvalidation) {
        let harness = Harness(on: [0, 1, 2])
        harness.machine.mode = mode
        // Any wait would end in the failure "nobody answers".
        harness.machine.progress = {}
        harness.protocolUnderTest.setAlone(true)
        harness.shootDown(range(4), from: 1)
        #expect(harness.machine.sent.isEmpty && harness.machine.othersAsked.isEmpty)
        #expect(harness.machine.forgot[1] == [range(4)] && harness.machine.forgot[0].isEmpty)
        harness.protocolUnderTest.setAlone(false)
        harness.machine.progress = { [unowned harness] in harness.deliver() }
        harness.shootDown(range(5), from: 1)
        #expect(mode == .direct ? harness.machine.othersAsked.count == 1 : harness.machine.sent == [0, 2])
    }

    @Test func aLargeRangeForgetsEverything() {
        let harness = Harness(on: [0, 1])
        harness.shootDown(range(0, 32), from: 0)
        harness.shootDown(range(0, 33), from: 0)
        #expect(harness.machine.forgot[0] == [range(0, 32), nil] && harness.machine.forgot[1] == [range(0, 32), nil])
    }

    /// The second initiator asks while the first waits: a CPU that both ask gets one
    /// interrupt, and answers both.
    @Test func twoInitiators() {
        let harness = Harness(on: [0, 1, 2])
        var second = false
        harness.machine.progress = { [unowned harness] in
            if !second {
                second = true
                harness.shootDown(range(2), from: 1)
            } else {
                harness.deliver()
            }
        }
        harness.shootDown(range(1), from: 0)
        // CPU 0 asks 1 and 2. CPU 1 asks 0, and 2 already has an interrupt on the way.
        #expect(harness.machine.sent == [1, 2, 0])
        #expect(Set(harness.machine.forgot[2].map { $0!.start.rawValue }) == [range(1).start.rawValue, range(2).start.rawValue])
        #expect(harness.machine.forgot[1].contains(range(1)) && harness.machine.forgot[0].contains(range(2)))
        #expect(harness.machine.interrupts.isEmpty)
    }

    /// A CPU whose interrupt was lost answers when it joins.
    @Test func aCpuThatStarts() {
        let harness = Harness(on: [0, 3])
        harness.machine.deaf = 3
        harness.machine.progress = { [unowned harness] in harness.join(3) }
        harness.shootDown(range(7), from: 0)
        #expect(harness.machine.forgot[3] == [nil, range(7)])
    }

    @Test func whereHardwareTellsTheOthers() {
        let harness = Harness(on: [0, 1, 4])
        harness.machine.mode = .direct
        harness.shootDown(range(3), from: 1)
        var others = CpuSet()
        others.insert(0)
        others.insert(4)
        #expect(harness.machine.sent.isEmpty && harness.machine.forgot[1] == [range(3)])
        #expect(harness.machine.othersAsked.count == 1 && harness.machine.othersAsked[0] == (range(3), others))
    }
}
