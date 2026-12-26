// SPDX-License-Identifier: BSD-2-Clause
//
// "Gathering against sleep, a second gatherer, an exit, a stop, and a new thread" of
// docs/lld/process-lifecycle.md, and a signal that comes during a stop. What runs are the
// kernel's steps: Gather.swift, Stop.swift, LookAtAttention.swift and ReturnToUser.swift of
// services/process, and posting and telling from SignalSteps.swift. What the locks guard is
// words of the model. As in SignalModels.swift no thread sleeps in `Exec.wait`: a woken one
// is a bit in the word that it waits for, and the waking itself is the model "Attention".
import Check
import CheckedWorld
import Core
import KernelFoundation
@testable import Processes
import Signals
import Testing

/// Beside `Attention`'s bits in a thread's word: a wake-up of a wait list that it is on.
private var woken: UInt64 { 1 << 32 }
private var allBits: UInt64 { 0x1f }
private var interrupting: UInt64 { (Attention.signal | .stop | .end | .traced).rawValue }

private enum Plant {
    case nothing
    /// PLANTED: the others are asked before the gathering is written down.
    case askedFirst
    /// PLANTED: `thr_exit` does not mark itself.
    case notCounted
    /// PLANTED: an exit ends for a gathering at the boundary as for one to end.
    case givesWay
    /// PLANTED: a new thread does not ask itself for what is under way.
    case noBit
    /// PLANTED: off the list while still in the program's memory.
    case listFirst
    /// PLANTED: a parked thread takes a signal before it looks at the gathering again.
    case signalsFirst
    /// PLANTED: a thread that parks or stops does not tell the parent.
    case tellsNobody
    /// PLANTED: the sender of `SIGKILL` does not clear the stop.
    case stopStays
    /// PLANTED: the sender takes no stop though all are parked.
    case nobodyTakes
    /// PLANTED: a gathering wakes no thread that is stopped inside a wait.
    case noWake
    /// PLANTED: a thread that goes on after a stop does not look again.
    case noLookAgain
    /// PLANTED: `execve` puts the new memory in place before the others are gone.
    case memoryFirst
    /// PLANTED: `execve` wakes the parent of `vfork` before the memory is swapped.
    case wakesFirst
    /// PLANTED: `execve` ends the old program before the others are gone.
    case oldFirst
}

/// The words of one process, under its lock.
private final class World {
    let model: Model
    let world: CheckedWorld
    let tree, lock: CheckedWorld.Lock
    let plant: Plant
    let threads: Int
    /// 0: none. Else the gatherer's serial times four, and 1 for the boundary, 2 for the end.
    let gathering: Plain<UInt64>
    /// 0: not stopped. 1: stopped, and the parent not told. 2: told.
    let stopped: Plain<UInt64>
    let pending, exiting, gatheredWaiters, resumedWaiters: Plain<UInt64>
    let listed, parked, stoppedMark, ending, note: [Plain<UInt64>]
    /// What `attention` is in the kernel, and `woken`.
    let attention: [Check.Atomic<UInt64>]
    let inMemory: [Plain<UInt64>]
    /// How often the parent was woken, and a signal delivered.
    let news, delivered: Check.Atomic<UInt64>
    /// A gatherer has found the others out of the way.
    let isThrough: Check.Atomic<UInt64>
    let exits: Plain<UInt64>
    /// 1 while a child of `vfork` has the memory.
    let borrowed: Plain<UInt64>
    /// What `execve` changes: the memory in the process's place, the rest of its state, and
    /// whether the old program has been ended. And how often it was committed.
    let memory, state, oldEnded, commits: Plain<UInt64>
    /// The thread that posts, by the model's number.
    var sender = -1

    init(_ model: Model, _ plant: Plant, threads: Int, listed: Int? = nil) {
        self.model = model
        self.plant = plant
        self.threads = threads
        world = CheckedWorld(model)
        tree = world.makeLock("tree", .processTree)
        lock = world.makeLock("process", .process)
        gathering = model.plain("gathering")
        stopped = model.plain("stopped")
        pending = model.plain("pending")
        exiting = model.plain("exiting")
        gatheredWaiters = model.plain("gathered")
        resumedWaiters = model.plain("resumed")
        self.listed = (0..<threads).map { model.plain("listed \($0)", $0 < listed ?? threads ? 1 : 0) }
        parked = (0..<threads).map { model.plain("parked \($0)") }
        stoppedMark = (0..<threads).map { model.plain("stopped \($0)") }
        ending = (0..<threads).map { model.plain("ending \($0)") }
        note = (0..<threads).map { model.plain("note \($0)") }
        attention = (0..<threads).map { model.atomic("attention \($0)") }
        // One that is not on the list at the start has not been in the program.
        inMemory = (0..<threads).map { model.plain("in memory \($0)", $0 < listed ?? threads ? 1 : 0) }
        news = model.atomic("news")
        delivered = model.atomic("delivered")
        isThrough = model.atomic("through")
        exits = model.plain("exits")
        borrowed = model.plain("borrowed", 1)
        memory = model.plain("memory")
        state = model.plain("state")
        oldEnded = model.plain("old program ended")
        commits = model.plain("commits")
    }

    func host(_ me: Int) -> Host { Host(it: self, me: me) }

    /// Whether this run plants `what`, which is called `name`.
    func isPlanted(_ what: Plant, _ name: String) -> Bool { plant == what && model.mutated(name) }

    /// The process ended by one exit, and nothing is left on its list.
    var notEnded: String? {
        if exits.value != 1 { return "the process has not ended once" }
        return listed.contains { $0.value != 0 } ? "a thread is left on the list" : nil
    }
}

private struct Threads: ThreadsTarget {
    let it: World

    private func next(from index: Int) -> Int? {
        var at = index
        while at < it.threads {
            if it.listed[at].load() != 0 { return at }
            at += 1
        }
        return nil
    }

    mutating func firstThread() -> Int? { next(from: 0) }
    mutating func thread(after name: Int) -> Int? { next(from: name + 1) }
    mutating func standing(of name: Int) -> ThreadStanding {
        ThreadStanding(serial: UInt64(name) + 1, number: Int32(name), mask: .none,
                       isParked: it.parked[name].load() != 0, isStopped: it.stoppedMark[name].load() != 0,
                       isEnding: it.ending[name].load() != 0)
    }
    mutating func storeMask(_ mask: SignalSet, of name: Int) {}
    mutating func storeParked(_ isParked: Bool, of name: Int) { it.parked[name].store(isParked ? 1 : 0) }
    mutating func ask(_ name: Int, _ bits: Attention, _: inout Spinning) {
        _ = it.attention[name].bitwiseOr(bits.rawValue, ordering: .sequentiallyConsistent)
    }

    mutating func action(of signal: Signal) -> SignalAction {
        SignalAction(handler: signal == .user1 ? 0x1000 : 0)
    }
    /// A thread's own queue is not modelled: nothing is sent to one.
    mutating func pending(of name: Int?) -> SignalSet {
        name == nil ? SignalSet(low: it.pending.load()) : .none
    }
    mutating func throwAway(_ signals: SignalSet, of name: Int?) {
        if name == nil { it.pending.store(it.pending.load() & ~signals.low) }
    }
    mutating func dequeue(_ signal: Signal, of name: Int?) -> SignalInfo? {
        guard name == nil, pending(of: nil).contains(signal) else { return nil }
        it.pending.store(it.pending.load() & ~SignalSet(signal).low)
        return SignalInfo(signal, .none)
    }

    var isStopped: Bool { it.stopped.load() != 0 }
    var isBorrowing: Bool { false }
    var realUser: UInt32 { 0 }
    mutating func stop(by signal: Signal) { it.stopped.store(1) }
    mutating func clearStop() {
        if it.model.currentThread() == it.sender && it.isPlanted(.stopStays, "SIGKILL leaves the stop") { return }
        it.stopped.store(0)
    }
    mutating func takeUntoldStop() -> Signal? {
        if it.stopped.load() != 1 { return nil }
        it.stopped.store(2)
        return .stop
    }
    mutating func noteContinued() {}
    mutating func takeContinued() -> Bool { false }

    mutating func settleStop(_ outside: SignalCondition) -> Bool {
        if it.model.currentThread() == it.sender && it.isPlanted(.nobodyTakes, "the sender takes no stop") {
            return false
        }
        return settleStopForParked(outside)
    }

    var gathering: Gathering? {
        get {
            let word = it.gathering.load()
            return word == 0 ? nil : Gathering(gatherer: word >> 2, kind: word & 3 == 1 ? .boundary : .end)
        }
        set {
            guard let newValue else { return it.gathering.store(0) }
            it.gathering.store(newValue.gatherer << 2 | (newValue.kind == .boundary ? 1 : 2))
        }
    }
    mutating func storeStopped(_ isStopped: Bool, of name: Int) { it.stoppedMark[name].store(isStopped ? 1 : 0) }
    mutating func storeEnding(of name: Int) {
        // Only `thr_exit` marks the running thread while nobody gathers.
        if it.plant == .notCounted && it.note[name].load() == 0 && gathering == nil
            && it.model.mutated("no count for a thread that ends itself") {
            return
        }
        it.ending[name].store(1)
    }
    mutating func noteKind(of name: Int) -> EndingKind? {
        switch it.note[name].load() {
        case 1: .thread
        case 2: .process
        default: nil
        }
    }
    mutating func noteKilled(by signal: Signal, hasCore: Bool, of name: Int) { it.note[name].store(2) }
    mutating func noteThreadExit(of name: Int) { it.note[name].store(1) }
    mutating func takeMaskBefore(of name: Int) -> SignalSet? { nil }
    mutating func unlink(_ name: Int) { it.listed[name].store(0) }
}

private struct Host: ThreadHost {
    typealias Target = Threads
    let it: World
    let me: Int

    func locked<R>(_ context: inout Sleepable, _ body: (inout Threads, Int, inout Spinning) -> R) -> R {
        var target = Threads(it: it)
        return it.world.withLock(it.lock, &context) { spinning in body(&target, me, &spinning) }
    }
    func lockedWithTree<R>(
        _ context: inout Sleepable, _ body: (SignalCondition, inout Threads, Int, inout Spinning) -> R
    ) -> R {
        var target = Threads(it: it)
        return it.world.withLock(it.tree, &context) { outer in
            it.world.withLock(it.lock, &outer) { spinning in
                body(it.exiting.load() != 0 ? .exiting : .none, &target, me, &spinning)
            }
        }
    }

    func wake(_ list: ProcessList, _ target: inout Threads, _ spinning: inout Spinning) {
        // Its begin, and not its end.
        if list == .resumed && it.gathering.load() != 0 && it.isPlanted(.noWake, "stopped ones are not woken") { return }
        let waiters = list == .gathered ? it.gatheredWaiters : it.resumedWaiters
        let those = waiters.load()
        if those == 0 { return }
        waiters.store(0)
        for thread in 0..<it.threads where those >> thread & 1 != 0 {
            _ = it.attention[thread].bitwiseOr(woken, ordering: .sequentiallyConsistent)
        }
    }

    func sleep(
        on list: ProcessList, endsForEnd: Bool, _ context: inout Sleepable,
        _ isDone: (inout Threads, Int, inout Spinning) -> Bool
    ) -> Bool {
        let waiters = list == .gathered ? it.gatheredWaiters : it.resumedWaiters
        while true {
            let done = locked(&context) { target, name, spinning in
                if isDone(&target, name, &spinning) {
                    waiters.store(waiters.load() & ~(1 << UInt64(me)))
                    return true
                }
                waiters.store(waiters.load() | 1 << UInt64(me))
                _ = it.attention[me].bitwiseAnd(~woken, ordering: .sequentiallyConsistent)
                return false
            }
            if done { return true }
            let mask = woken | (endsForEnd ? Attention.end.rawValue : 0)
            let word = it.attention[me].wait(ordering: .sequentiallyConsistent) { $0 & mask != 0 }
            if endsForEnd && word & Attention.end.rawValue != 0 {
                locked(&context) { _, _, _ in waiters.store(waiters.load() & ~(1 << UInt64(me))) }
                return false
            }
        }
    }

    func tellOfStop(_ context: inout Sleepable) {
        if it.isPlanted(.tellsNobody, "nobody tells the parent") { return }
        var family = Family(it: it)
        it.world.withLock(it.tree, &context) { spinning in family.tellOfStop(1, &spinning) }
    }

    func ownAttention() -> Attention {
        Attention(rawValue: it.attention[me].load(ordering: .sequentiallyConsistent) & allBits)
    }
    func setOwnAttention(_ bits: Attention) {
        _ = it.attention[me].bitwiseOr(bits.rawValue, ordering: .sequentiallyConsistent)
    }
    func clearOwnAttention(_ bits: Attention) {
        _ = it.attention[me].bitwiseAnd(~bits.rawValue, ordering: .sequentiallyConsistent)
    }

    func leaveMemory() { it.inMemory[me].store(0) }
    func release(_ context: inout Sleepable) {}
    func deliver(_ taken: TakenSignal, _ context: inout Sleepable) {
        _ = it.delivered.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }
    func exit(_ context: inout Sleepable) {
        lockedWithTree(&context) { _, target, name, _ in
            it.model.expect(target.isAlone(name), "an exit that is not alone")
            for other in 0..<it.threads where other != me && it.listed[other].load() == 0 {
                it.model.expect(it.inMemory[other].load() == 0, "a thread off the list is in the program's memory")
            }
            it.exiting.store(1)
            it.pending.store(0)
            it.exits.store(it.exits.load() + 1)
        }
    }

    // MARK: Where the bugs are planted

    func startGathering(_ kind: Gathering.Kind, clearsStop: Bool, _ context: inout Sleepable) -> GatherStart {
        if it.plant != .askedFirst || !it.model.mutated("asked before it is written down") {
            return startInOneHold(kind, clearsStop: clearsStop, &context)
        }
        locked(&context) { target, name, spinning in target.ask(othersThan: name, for: kind, &spinning) }
        return locked(&context) { target, name, _ in
            target.gathering = Gathering(gatherer: UInt64(me) + 1, kind: kind)
            return .mine
        }
    }

    func waitsOut(_ kind: Gathering.Kind) -> Bool {
        if it.isPlanted(.givesWay, "an exit gives way to a fork") { return false }
        return isWaitedOut(kind)
    }

    func leaveProcess(_ context: inout Sleepable) {
        if it.plant != .listFirst || !it.model.mutated("off the list before the kernel's root") {
            return leaveInOrder(&context)
        }
        takeOffList(&context)
        leaveMemory()
    }

    func goOn(_ target: inout Threads, _ name: Int, _ spinning: inout Spinning) {
        if it.isPlanted(.noLookAgain, "no second look after a stop") { return }
        lookAfterStop(&target, name, &spinning)
    }

    func stayParked(_ target: inout Threads, _ name: Int, _ spinning: inout Spinning) {
        if it.plant != .signalsFirst || !it.model.mutated("a parked thread looks at signals first") { return }
        if target.takeSignal(for: name, .none, &spinning)?.taking == .handle {
            it.model.expect(it.isThrough.load(ordering: .sequentiallyConsistent) == 0,
                            "a parked thread writes while the gatherer takes the memory to be still")
        }
    }

    func askUnderWay(_ target: inout Threads, _ name: Int, _ spinning: inout Spinning) {
        if it.isPlanted(.noBit, "a new thread without the bit") { return }
        askForWhatIsUnderWay(&target, name, &spinning)
    }
}

// MARK: `execve`

/// What the model's new program is: nothing to hold.
private struct Program: ~Copyable {}

extension Host: ExecveHost {
    /// No other thread is on the list, and none is in the program's memory.
    private func expectAlone(_ target: inout Threads, _ name: Int, _ what: String) {
        it.model.expect(target.isAlone(name), what)
        for other in 0..<it.threads where other != me && it.listed[other].load() == 0 {
            it.model.expect(it.inMemory[other].load() == 0, what)
        }
        it.model.expect(it.isThrough.load(ordering: .sequentiallyConsistent) == 0, what)
    }

    func takeNewMemory(_ new: inout Program, _ context: inout Sleepable) {
        locked(&context) { target, name, _ in
            expectAlone(&target, name, "the memory is swapped under another thread")
            it.model.expect(it.exiting.load() == 0, "an exiting process takes a new program")
            it.memory.store(1)
        }
    }

    func takeNewState(_ new: inout Program, _ context: inout Sleepable) -> Bool {
        locked(&context) { target, name, _ in
            expectAlone(&target, name, "the state is changed under another thread")
            it.state.store(1)
            it.commits.store(it.commits.load() + 1)
        }
        return true
    }

    func giveMemoryBack(_ context: inout Sleepable) {
        locked(&context) { _, _, _ in
            if it.borrowed.load() == 0 { return }
            it.model.expect(it.memory.load() == 1, "the parent is woken while the child runs on its memory")
            it.borrowed.store(0)
            // The parent is the last of the model's threads.
            _ = it.attention[it.threads - 1].bitwiseOr(woken, ordering: .sequentiallyConsistent)
        }
    }

    func endOldProgram(_ new: inout Program, _ context: inout Sleepable) {
        locked(&context) { target, name, _ in
            expectAlone(&target, name, "the old program is ended under another thread")
            it.oldEnded.store(it.oldEnded.load() + 1)
        }
    }

    func commitInOrder(_ new: inout Program, _ context: inout Sleepable) -> Bool {
        if it.plant == .memoryFirst && it.model.mutated("the memory is swapped before the others are gone") {
            takeNewMemory(&new, &context)
            endOthers(&context)
        } else if it.plant == .wakesFirst && it.model.mutated("the parent is woken first") {
            endOthers(&context)
            giveMemoryBack(&context)
            takeNewMemory(&new, &context)
        } else if it.plant == .oldFirst && it.model.mutated("the old program is ended first") {
            endOldProgram(&new, &context)
            endOthers(&context)
            takeNewMemory(&new, &context)
        } else {
            return takeOver(&new, &context)
        }
        _ = takeNewState(&new, &context)
        return true
    }
}

/// `execve` by a call: gathered at the boundary, committed, and then the new program's end.
/// Made again when another thread gathers, as a call that restarts.
private func execute(_ host: Host) {
    var context = Sleepable()
    while !host.gatherAtBoundary(&context) {
        if !wayBack(host) { return }
    }
    var new = Program()
    _ = host.commitInOrder(&new, &context)
    if wayBack(host) { leave(host) }
}

/// What holds at the end of a run with `execve`: it committed once or not at all, and all of
/// it or nothing.
private func executed(_ it: World) -> String? {
    if it.listed.contains(where: { $0.value != 0 }) { return "a thread is left on the list" }
    if it.commits.value > 1 { return "two threads have committed a program" }
    if it.memory.value != it.state.value { return "a process has half of a new program" }
    return nil
}

/// `execve` against `_exit` of another thread.
private func exitAndCommit(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("executes") { execute(it.host(0)) }
        _ = model.thread("exits") { exitProcess(it.host(1)) }
        model.atEnd { executed(it) }
    }
}

/// Two threads that call `execve` at once.
private func twoExecutions(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        for number in 0..<2 { _ = model.thread("execve \(number)") { execute(it.host(number)) } }
        model.atEnd { executed(it) ?? (it.commits.value == 1 ? nil : "no program is committed") }
    }
}

/// `execve` against `fork` of another thread, whose copy of the memory may not be disturbed.
private func forkAndExecution(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("executes") { execute(it.host(0)) }
        _ = model.thread("forks") {
            let host = it.host(1)
            _ = fork(host)
            _ = run(host)
        }
        model.atEnd { executed(it) ?? (it.commits.value == 1 ? nil : "no program is committed") }
    }
}

/// A `vfork` child calls `execve`: its parent goes on once the child has its own memory.
private func childExecutes(_ plant: Plant) -> (Model) -> Void {
    { model in
        // The second thread is the parent's, which is not on the child's list.
        let it = World(model, plant, threads: 2, listed: 1)
        _ = model.thread("the child") { execute(it.host(0)) }
        _ = model.thread("the parent") {
            _ = it.attention[1].wait(ordering: .sequentiallyConsistent) { $0 & woken != 0 }
            var context = Sleepable()
            it.world.withLock(it.lock, &context) { _ in
                model.expect(it.borrowed.load() == 0, "the parent runs while the child has the memory")
                model.expect(it.memory.load() == 1, "the parent runs while the child runs on its memory")
            }
        }
        model.atEnd { executed(it) }
    }
}

// MARK: The parent

private struct Family: SignalFamily {
    let it: World
    mutating func parent(of member: Int) -> Int? { member == 1 ? 0 : nil }
    mutating func number(of member: Int) -> Int32 { Int32(member) }
    mutating func outside(_ member: Int) -> SignalCondition {
        member == 1 && it.exiting.load() != 0 ? .exiting : .none
    }
    /// The parent has no threads and ignores `SIGCHLD`, so its lock is not the model's.
    mutating func withSignals<R>(
        of member: Int, _ spinning: inout Spinning, _ body: (inout Family, inout Threads, inout Spinning) -> R
    ) -> R {
        if member == 0 {
            var none = Threads(it: it)
            return body(&self, &none, &spinning)
        }
        var target = Threads(it: it)
        return it.world.withLock(it.lock, &spinning) { inner in body(&self, &target, &inner) }
    }
    mutating func wakeWaiters(of member: Int, _: inout Spinning) {
        _ = it.news.wrappingAdd(1, ordering: .sequentiallyConsistent)
    }
    mutating func wakeStopped(of member: Int, _ target: inout Threads, _ spinning: inout Spinning) {
        it.host(0).wake(.resumed, &target, &spinning)
    }
    mutating func isRecordQueued(_: Int, _: inout Threads) -> Bool { true }
    mutating func writeRecord(_: Int, _: inout Threads, _: SignalInfo) {}
    mutating func queueRecord(_: Int, _: inout Threads) {}
    mutating func unqueueRecord(_: Int, _: inout Threads) {}
    mutating func handRecord(_: Int, _: inout Threads, to next: Int) {}
}

private func send(_ signal: Signal, _ it: World) {
    var family = Family(it: it)
    var context = Sleepable()
    it.world.withLock(it.tree, &context) { spinning in
        _ = family.deliverPost(signal, to: 1, thread: nil, current: 0, &spinning) { state, _ in
            state.it.pending.store(state.it.pending.load() | SignalSet(signal).low)
        }
    }
}

// MARK: What the threads do

/// The way back, as long as something asks. False when the thread has ended all it had.
private func wayBack(_ host: Host) -> Bool {
    var context = Sleepable()
    while host.ownAttention() != .none {
        if host.returnToUser(&context) == .neverAgain { return false }
    }
    return true
}

/// Its program runs until something asks for it, again and again, until it ends or `isDone`.
private func run(_ host: Host, until isDone: () -> Bool = { false }) -> Bool {
    while true {
        if !wayBack(host) { return false }
        if isDone() { return true }
        _ = host.it.attention[host.me].wait(ordering: .sequentiallyConsistent) { $0 & allBits != 0 }
    }
}

/// A call that sleeps until a signal, a stop, a gathering or the end ends it.
private func sleepInCall(_ host: Host) {
    var context = Sleepable()
    while true {
        _ = host.it.attention[host.me].wait(ordering: .sequentiallyConsistent) { $0 & interrupting != 0 }
        if case .interrupted = host.lookAtAttention(&context) { return }
    }
}

/// Ends the thread, however many are left.
private func leave(_ host: Host) {
    var context = Sleepable()
    if host.exitThread(&context) {
        _ = run(host)
    } else {
        host.leaveProcess(&context)
    }
}

/// `_exit`, as `enter` notes it.
private func exitProcess(_ host: Host) {
    var context = Sleepable()
    host.locked(&context) { _, name, _ in host.it.note[name].store(2) }
    host.setOwnAttention(.end)
    _ = wayBack(host)
}

/// A gathering at the boundary that finds the others out of the way, and is over. False when
/// another gathers.
private func fork(_ host: Host) -> Bool {
    var context = Sleepable()
    if !host.gatherAtBoundary(&context) { return false }
    let it = host.it
    it.isThrough.store(1, ordering: .sequentiallyConsistent)
    host.locked(&context) { target, name, _ in
        it.model.expect(target.areParked(othersThan: name), "a gatherer goes on with a thread that is not parked")
    }
    it.isThrough.store(0, ordering: .sequentiallyConsistent)
    host.endGathering(&context)
    return true
}

/// The wait on `released`, which a thread's end alone ends.
private func untilReleased(_ host: Host, _ context: inout Sleepable) -> Bool {
    let it = host.it
    while true {
        let isBack = host.locked(&context) { _, _, _ in
            if it.borrowed.load() == 0 { return true }
            _ = it.attention[host.me].bitwiseAnd(~woken, ordering: .sequentiallyConsistent)
            return false
        }
        if isBack { return true }
        let mask = woken | Attention.end.rawValue
        let word = it.attention[host.me].wait(ordering: .sequentiallyConsistent) { $0 & mask != 0 }
        if word & Attention.end.rawValue != 0 { return false }
    }
}

// MARK: The models

private enum Beside { case fork, exit, execution }

/// `vfork`'s parent waits for its child, which gives the memory back, while another thread
/// of it forks, exits, or commits an `execve`.
private func vforksParent(_ plant: Plant, _ beside: Beside) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("vforks") {
            let host = it.host(0)
            var context = Sleepable()
            host.waitAsVforkParent(&context) { context in untilReleased(host, &context) }
            let isParked = host.locked(&context) { target, name, _ in target.standing(of: name).isParked }
            if !isParked {
                model.expect(it.borrowed.load() == 0, "the parent runs while the child has the memory")
                model.expect(it.isThrough.load(ordering: .sequentiallyConsistent) == 0,
                             "the parent runs while a gatherer takes it to be parked")
            }
            if wayBack(host) { leave(host) }
        }
        _ = model.thread("beside") {
            let host = it.host(1)
            var context = Sleepable()
            switch beside {
            case .fork:
                _ = fork(host)
                if wayBack(host) { leave(host) }
            case .exit:
                exitProcess(host)
            case .execution:
                if !host.gatherAtBoundary(&context) { return }
                host.endOthers(&context)
                if wayBack(host) { leave(host) }
            }
        }
        _ = model.thread("the child") {
            var context = Sleepable()
            it.world.withLock(it.lock, &context) { _ in
                it.borrowed.store(0)
                _ = it.attention[0].bitwiseOr(woken, ordering: .sequentiallyConsistent)
            }
        }
        model.atEnd {
            if beside == .exit { return it.notEnded }
            return it.listed.contains { $0.value != 0 } ? "a thread is left on the list" : nil
        }
    }
}

/// A fork against a call that sleeps.
private func forkAndSleeper(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        let done = model.atomic("done", UInt64(0))
        _ = model.thread("forks") {
            _ = fork(it.host(0))
            done.store(1, ordering: .sequentiallyConsistent)
            leave(it.host(0))
        }
        _ = model.thread("sleeps") {
            let host = it.host(1)
            sleepInCall(host)
            _ = wayBack(host)
            _ = done.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            leave(host)
        }
        model.atEnd { it.gathering.value == 0 ? nil : "a gathering is left" }
    }
}

/// Two that gather at once: one restarts after the other.
private func twoForks(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        for number in 0..<2 {
            _ = model.thread("forks \(number)") {
                let host = it.host(number)
                while !fork(host) { _ = wayBack(host) }
                _ = wayBack(host)
                leave(host)
            }
        }
        model.atEnd { it.gathering.value == 0 ? nil : "a gathering is left" }
    }
}

/// An exit while another thread forks.
private func exitAndFork(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("forks") {
            let host = it.host(0)
            _ = fork(host)
            _ = run(host)
        }
        _ = model.thread("exits") { exitProcess(it.host(1)) }
        model.atEnd { it.notEnded }
    }
}

/// `execve`'s commit against an exit: one of the two ends the other.
private func exitAndExecution(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("executes") {
            let host = it.host(0)
            var context = Sleepable()
            if !host.gatherAtBoundary(&context) {
                _ = run(host)
                return
            }
            host.endOthers(&context)
            host.locked(&context) { target, name, _ in
                model.expect(target.isAlone(name), "a commit that has not ended the others")
            }
            if wayBack(host) { leave(host) }
        }
        _ = model.thread("exits") { exitProcess(it.host(1)) }
        model.atEnd { it.listed.contains { $0.value != 0 } ? "a thread is left on the list" : nil }
    }
}

/// Two that end at once by `thr_exit`: the last one calls `_exit`.
private func twoThreadExits(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        for number in 0..<2 {
            _ = model.thread("thr_exit \(number)") {
                let host = it.host(number)
                var context = Sleepable()
                if host.exitThread(&context) { _ = run(host) } else { exitProcess(host) }
            }
        }
        model.atEnd { it.notEnded }
    }
}

/// An exit, or with `forks` a fork, against a thread that another makes just then.
private func newThread(_ plant: Plant, forks: Bool) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 3, listed: 2)
        let made = model.atomic("made", UInt64(0))
        _ = model.thread("gathers") {
            let host = it.host(0)
            if forks {
                _ = fork(host)
                leave(host)
            } else {
                exitProcess(host)
            }
        }
        _ = model.thread("makes") {
            let host = it.host(1)
            var context = Sleepable()
            // What `ProcessState.add` does.
            host.locked(&context) { target, _, _ in
                it.listed[2].store(1)
                if target.gathering?.kind == .end { target.storeEnding(of: 2) }
            }
            made.store(1, ordering: .sequentiallyConsistent)
            if forks {
                if wayBack(host) { leave(host) }
            } else {
                _ = run(host)
            }
        }
        _ = model.thread("new") {
            let host = it.host(2)
            var context = Sleepable()
            _ = made.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            host.begin(&context)
            if forks {
                if wayBack(host) { leave(host) }
            } else {
                _ = run(host)
            }
        }
        model.atEnd { forks ? (it.listed.contains { $0.value != 0 } ? "a thread is left" : nil) : it.notEnded }
    }
}

/// A thread that has a signal parks, as in `vfork`, while another forks.
private func parkedWithASignal(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("forks") {
            _ = fork(it.host(0))
            leave(it.host(0))
        }
        _ = model.thread("parks") {
            let host = it.host(1)
            var context = Sleepable()
            // Sent to the process after the thread's last look.
            host.locked(&context) { _, _, _ in it.pending.store(SignalSet(.user1).low) }
            host.park(&context)
            _ = host.unpark(&context)
            _ = wayBack(host)
            leave(host)
        }
    }
}

/// `SIGSTOP`, the parent hears of it, and `SIGKILL`: a thread in its program, and one in a
/// call that sleeps.
private func stopAndKill(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        _ = model.thread("runs") { _ = run(it.host(0)) }
        _ = model.thread("sleeps") {
            let host = it.host(1)
            sleepInCall(host)
            _ = run(host)
        }
        it.sender = model.thread("posts") {
            send(.stop, it)
            _ = it.news.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            send(.kill, it)
        }
        model.atEnd { it.notEnded }
    }
}

/// A stop to a process whose one thread parks, as in `vfork`, or is parked already.
private func stopWhileParked(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 1)
        let done = model.atomic("done", UInt64(0))
        _ = model.thread("parks") {
            let host = it.host(0)
            var context = Sleepable()
            host.park(&context)
            // The child gives the memory back only after the parent has heard of the stop.
            _ = it.news.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            _ = host.unpark(&context)
            _ = wayBack(host)
            // Back in its program, it ends only when both have been sent.
            while wayBack(host) {
                // An old wake-up is forgotten before the look at what the poster does last.
                _ = it.attention[0].bitwiseAnd(~woken, ordering: .sequentiallyConsistent)
                if done.load(ordering: .sequentiallyConsistent) != 0 { break }
                _ = it.attention[0].wait(ordering: .sequentiallyConsistent) { $0 & (allBits | woken) != 0 }
            }
            leave(host)
        }
        it.sender = model.thread("posts") {
            // Sent while it may still be at work: then it takes the stop itself, or its
            // parking does.
            send(.stop, it)
            _ = it.news.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            send(.resume, it)
            done.store(1, ordering: .sequentiallyConsistent)
            _ = it.attention[0].bitwiseOr(woken, ordering: .sequentiallyConsistent)
        }
        model.atEnd { it.stopped.value == 0 ? nil : "left stopped" }
    }
}

/// A thread that is stopped inside a wait, and one that forks.
private func stoppedInAWaitAndAFork(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 2)
        let done = model.atomic("done", UInt64(0))
        _ = model.thread("sleeps") {
            let host = it.host(0)
            sleepInCall(host)
            _ = wayBack(host)
            _ = done.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            _ = wayBack(host)
            leave(host)
        }
        let sent = model.atomic("sent", UInt64(0))
        _ = model.thread("forks") {
            let host = it.host(1)
            var context = Sleepable()
            _ = host.startGathering(.boundary, clearsStop: false, &context)
            // The gatherer's wait, up to where it may go on only once the process does.
            host.park(&context)
            _ = host.sleep(on: .gathered, endsForEnd: false, &context) { target, name, _ in
                target.areParked(othersThan: name)
            }
            _ = sent.wait(ordering: .sequentiallyConsistent) { $0 != 0 }
            send(.resume, it)
            _ = host.unpark(&context)
            host.endGathering(&context)
            done.store(1, ordering: .sequentiallyConsistent)
            _ = wayBack(host)
            leave(host)
        }
        it.sender = model.thread("posts") {
            send(.stop, it)
            sent.store(1, ordering: .sequentiallyConsistent)
        }
        model.atEnd { it.stopped.value == 0 ? nil : "left stopped" }
    }
}

/// A signal that comes while the process is stopped, or as it stops, is taken after
/// `SIGCONT`.
private func signalDuringAStop(_ plant: Plant) -> (Model) -> Void {
    { model in
        let it = World(model, plant, threads: 1)
        _ = model.thread("runs") {
            let host = it.host(0)
            _ = run(host) { it.delivered.load(ordering: .sequentiallyConsistent) != 0 }
        }
        it.sender = model.thread("posts") {
            send(.stop, it)
            send(.user1, it)
            send(.resume, it)
        }
        model.atEnd { it.delivered.value == 0 ? "the signal is not taken" : nil }
    }
}

struct GatherModels {
    @Test func gatheringHolds() {
        verify("a fork and a sleeper", nil, preemptions: 2, forkAndSleeper(.nothing))
        verify("two forks", nil, preemptions: 2, twoForks(.nothing))
        verify("an exit and a fork", nil, preemptions: 2, exitAndFork(.nothing))
        verify("an exit and execve's commit", nil, preemptions: 2, exitAndExecution(.nothing))
        verify("two thr_exit", nil, preemptions: 2, twoThreadExits(.nothing))
        verify("a new thread and an exit", nil, preemptions: 2, newThread(.nothing, forks: false))
        verify("a new thread and a fork", nil, preemptions: 2, newThread(.nothing, forks: true))
        verify("a parked thread with a signal", nil, preemptions: 2, parkedWithASignal(.nothing))
    }

    @Test func vforksWaitHolds() {
        verify("vfork's parent and a fork", nil, preemptions: 2, vforksParent(.nothing, .fork))
        verify("vfork's parent and an exit", nil, preemptions: 2, vforksParent(.nothing, .exit))
        verify("vfork's parent and execve's commit", nil, preemptions: 2, vforksParent(.nothing, .execution))
    }

    @Test func stopsHold() {
        verify("a stop and a kill", nil, preemptions: 2, stopAndKill(.nothing))
        verify("a stop while parked", nil, preemptions: 2, stopWhileParked(.nothing))
        verify("stopped in a wait, and a fork", nil, preemptions: 2, stoppedInAWaitAndAFork(.nothing))
        verify("a signal during a stop", nil, preemptions: 2, signalDuringAStop(.nothing))
    }

    @Test func plantedBugsAreFound() {
        verify("a fork and a sleeper", .deadlock, plant: "asked before it is written down", shorten: 0,
               forkAndSleeper(.askedFirst))
        verify("two thr_exit", .assertion, plant: "no count for a thread that ends itself", shorten: 0,
               twoThreadExits(.notCounted))
        verify("an exit and a fork", .deadlock, plant: "an exit gives way to a fork", shorten: 0,
               exitAndFork(.givesWay))
        verify("a new thread and an exit", .deadlock, plant: "a new thread without the bit", shorten: 0,
               newThread(.noBit, forks: false))
        // Two threads write and read the same memory word with nothing between.
        verify("an exit and a fork", .race, plant: "off the list before the kernel's root", shorten: 0,
               exitAndFork(.listFirst))
        verify("a parked thread with a signal", .assertion, plant: "a parked thread looks at signals first",
               shorten: 0, parkedWithASignal(.signalsFirst))
        verify("a stop and a kill", .deadlock, plant: "nobody tells the parent", shorten: 0, stopAndKill(.tellsNobody))
        verify("a stop and a kill", .deadlock, plant: "SIGKILL leaves the stop", shorten: 0, stopAndKill(.stopStays))
        verify("a stop while parked", .deadlock, plant: "the sender takes no stop", shorten: 0,
               stopWhileParked(.nobodyTakes))
        verify("stopped in a wait, and a fork", .deadlock, plant: "stopped ones are not woken", shorten: 0,
               preemptions: 2, stoppedInAWaitAndAFork(.noWake))
        verify("a signal during a stop", .deadlock, plant: "no second look after a stop", shorten: 0,
               signalDuringAStop(.noLookAgain))
    }

    @Test func executionHolds() {
        verify("execve and _exit", nil, preemptions: 2, exitAndCommit(.nothing))
        verify("two execve", nil, preemptions: 2, twoExecutions(.nothing))
        verify("execve and fork", nil, preemptions: 2, forkAndExecution(.nothing))
        verify("a vfork child's execve", nil, preemptions: 2, childExecutes(.nothing))
    }

    @Test func plantedExecutionBugsAreFound() {
        verify("two execve", .assertion, plant: "the memory is swapped before the others are gone", shorten: 0,
               preemptions: 2, twoExecutions(.memoryFirst))
        verify("execve and _exit", .assertion, plant: "the old program is ended first", shorten: 0,
               preemptions: 2, exitAndCommit(.oldFirst))
        verify("a vfork child's execve", .assertion, plant: "the parent is woken first", shorten: 0,
               preemptions: 2, childExecutes(.wakesFirst))
    }
}
