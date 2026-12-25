// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
@testable import Core
import KernelFoundation
import Synchronization

/// A world of threads for tests on the host, where one of them runs at a time. It checks the
/// order of locks, and does not switch: `switchTo` only notes what was asked.
final class ExecState {
    var held: [LockRank] = []
    var isMasked = 0
    var cpu = 0
    var cpuCount = 0
    /// By CPU.
    var current: [ThreadRef] = []
    var hardwareTimer: [UInt64?] = []
    var clock: UInt64 = 0
    var interrupts: [(cpu: Int, kind: InterCpu)] = []
    var exited: [ThreadRef] = []
    var fired: [TimerRef] = []
    /// What happens while the thread that switches away is gone. It must switch back.
    var onSwitch: (() -> Void)?
    var random: UInt64?
    /// The threads that have a program, and what the layer above says to them.
    var programs: Set<UInt64> = []
    var onLook: (() -> Look)?
    var holdsLocks = false
    fileprivate var lending: UnsafeMutablePointer<Lending<HostWorld>>?
    fileprivate var threads: [UInt64: UnsafeMutablePointer<ThreadCore<HostWorld>>] = [:]
    fileprivate var timers: [UInt64: UnsafeMutablePointer<TimerNode<HostWorld>>] = [:]
    fileprivate var cpus: [UnsafeMutablePointer<CpuExec<HostWorld>>] = []
}

/// An atomic, though one thread uses it: a type that `borrow` hands out through a protocol
/// must have an address, and one made of references or numbers does not.
struct HostWord: AtomicWord, PlainWord, ~Copyable {
    private let atomic: Atomic<UInt64>
    init(_ value: UInt64) { atomic = Atomic(value) }
    func load() -> UInt64 { atomic.load(ordering: .relaxed) }
    func store(_ value: UInt64) { atomic.store(value, ordering: .relaxed) }
    func load(_ order: LoadOrder) -> UInt64 { load() }
    func store(_ value: UInt64, _ order: StoreOrder) { store(value) }
    private func change(_ to: UInt64) -> UInt64 { atomic.exchange(to, ordering: .relaxed) }
    func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { change(value) }
    func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { change(load() &+ value) }
    func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { change(load() &- value) }
    func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { change(load() | bits) }
    func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { change(load() & bits) }
    func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
        if load() != expected { return false }
        store(value)
        return true
    }
}

struct HostWorld: ExecWorld {
    let state = ExecState()
    /// Memory objects, their frames and their ender: ObjectWorld.swift.
    let objects = HostObjects()
    /// Page tables and lists of mappings: SpaceWorld.swift.
    let spaces = HostSpaces()

    init() {
        let place = UnsafeMutablePointer<Lending<HostWorld>>.allocate(capacity: 1)
        place.initialize(to: Lending(self))
        state.lending = place
    }

    /// The atomic is for its address, as in `HostWord`.
    struct Lock: ~Copyable {
        let rank: LockRank
        private let place = Atomic<UInt8>(0)
        init(rank: LockRank) { self.rank = rank }
    }

    func makeWord(_ name: StaticString, _ value: UInt64) -> HostWord { HostWord(value) }
    func makePlain(_ name: StaticString, _ value: UInt64) -> HostWord { HostWord(value) }
    func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock { Lock(rank: rank) }

    // MARK: Making things. They are never freed.

    func addThread(priority: UInt8 = 120, boundTo cpu: Int? = nil) -> ThreadRef {
        let thread = ThreadRef(UInt64(state.threads.count + 1) * 2)
        let place = UnsafeMutablePointer<ThreadCore<HostWorld>>.allocate(capacity: 1)
        place.initialize(to: ThreadCore(self, priority: priority, boundTo: cpu))
        state.threads[thread.rawValue] = place
        return thread
    }

    func addTimer() -> TimerRef {
        let timer = TimerRef(UInt64(state.timers.count + 1) * 2)
        let place = UnsafeMutablePointer<TimerNode<HostWorld>>.allocate(capacity: 1)
        place.initialize(to: TimerNode(self))
        state.timers[timer.rawValue] = place
        return timer
    }

    func addCpu() {
        let place = UnsafeMutablePointer<CpuExec<HostWorld>>.allocate(capacity: 1)
        place.initialize(to: CpuExec(self))
        state.cpus.append(place)
        state.current.append(.none)
        state.hardwareTimer.append(nil)
        state.cpuCount += 1
    }

    // MARK: The world

    private func take(_ rank: LockRank) {
        // Two run queues may be held together, and two memory objects.
        let isPair = rank == .runQueue || rank == .memoryObject
        precondition(state.held.allSatisfy { $0.rawValue < rank.rawValue || (isPair && $0 == rank) }
                     && state.held.count(where: { $0 == rank }) < 2, "the order of locks")
        state.held.append(rank)
    }

    func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        take(lock.rank)
        defer { state.held.removeLast() }
        var spinning = Spinning()
        return body(&spinning)
    }
    func withLock<C: Context & ~Copyable, R>(
        _ lock: borrowing Lock, _ context: inout C, thenMasked next: (R, inout Masked) -> Void,
        _ body: (inout Spinning) -> R) -> R {
        let result = withLock(lock, &context, body)
        masked { next(result, &$0) }
        return result
    }
    func masked<R>(_ body: (inout Masked) -> R) -> R {
        state.isMasked += 1
        defer { state.isMasked -= 1 }
        return withInterruptsMasked { (masked: inout Masked) in body(&masked) }
    }
    func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R {
        var pinned = Pinned()
        return body(&pinned)
    }
    func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int { state.cpu }
    func cpuHint() -> Int { state.cpu }
    func wait(_ word: borrowing HostWord, until isDone: (UInt64) -> Bool) { precondition(isDone(word.load()), "waits for ever") }
    func fence() {}
    func interrupt(_ cpu: Int, _ kind: InterCpu) { state.interrupts.append((cpu, kind)) }

    subscript(thread: ThreadRef) -> ThreadCore<HostWorld> {
        @_unsafeSelfDependentResult borrow { state.threads[thread.rawValue]!.pointee }
    }
    subscript(timer: TimerRef) -> TimerNode<HostWorld> {
        @_unsafeSelfDependentResult borrow { place(of: timer).pointee }
    }
    subscript(cpu cpu: Int) -> CpuExec<HostWorld> { @_unsafeSelfDependentResult borrow { state.cpus[cpu].pointee } }

    /// A thread's timer is the first of its fields.
    private func place(of timer: TimerRef) -> UnsafeMutablePointer<TimerNode<HostWorld>> {
        guard let thread = timer.thread else { return state.timers[timer.rawValue]! }
        return UnsafeMutableRawPointer(state.threads[thread.rawValue]!).assumingMemoryBound(to: TimerNode<HostWorld>.self)
    }

    var cpuCount: Int { state.cpuCount }
    func currentThread() -> ThreadRef { state.current[state.cpu] }
    func switchTo(_ next: ThreadRef, _ context: inout Masked) -> ThreadRef {
        precondition(state.held.isEmpty)
        let left = state.current[state.cpu]
        state.current[state.cpu] = next
        guard let meanwhile = state.onSwitch else { return left }
        state.onSwitch = nil
        meanwhile()
        precondition(state.current[state.cpu] == left, "it did not switch back")
        // The thread that was left for the one that goes on.
        return next
    }
    func now() -> UInt64 { state.clock }
    func setTimer(at: UInt64?) { state.hardwareTimer[state.cpu] = at }
    func idleWait(_ context: inout Masked) {}
    func random() -> UInt64? { state.random }
    func hasProgram() -> Bool { state.programs.contains(currentThread().rawValue) }
    func lookAtAttention(_ context: inout Sleepable) -> Look {
        precondition(hasProgram() && state.held.isEmpty)
        return state.onLook!()
    }
    func holdsSleepLocks() -> Bool { state.holdsLocks }
    func fire(_ timer: TimerRef, _ context: inout InInterrupt) { state.fired.append(timer) }
    var lending: Lending<HostWorld> { @_unsafeSelfDependentResult borrow { state.lending!.pointee } }
    func exited(_ thread: ThreadRef, _ context: inout Masked) { state.exited.append(thread) }
}
