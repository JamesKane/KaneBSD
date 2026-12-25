// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Synchronization
import TmpFs
import Vfs

// The queue of pending signals and posting (docs/lld/process-lifecycle.md, Signals), with
// processes and threads of the kernel's own. The threads have no program, so they look at
// their `attention` when they will. The races have their models in check/Models.

private struct Random {
    var state: UInt64
    mutating func below(_ limit: UInt64) -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return (state >> 33) % limit
    }
}

private func pause(_ context: inout Sleepable) {
    sleepThread(until: platform.value.now() &+ platform.value.frequency / 20000, &context)
}

private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.now() &+ platform.value.frequency / 1000 * count }

/// Alive, with this parent. It is in no list of the tree: posting does not walk one.
@inline(never) private func newProcess(
    _ id: Int32, _ parent: ProcessRef?, _ group: borrowing Ref<ProcessGroup>, _ top: borrowing Use<Vnode>,
    _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    let made = SignalRecord(SignalInfo(.child, .exited), for: parent?.serial ?? 0)
    guard let record = Ref(made) else { throw .ENOMEM }
    let links = ProcessLinks(parent: parent, reaper: parent, group: group.share())
    let process = try Process(id: id, childSignal: record, links: links) {
        (serial) throws(Errno) in try newState(serial, top)
    }
    guard let process = Ref(process) else { throw .ENOMEM }
    processTree.value.withLock(&context) { tree, spinning in
        process.object.state.withLock(&spinning) { state, _ in process.object.advance(to: .alive, &tree, &state) }
    }
    return process
}

private func reference(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> ProcessRef {
    processTree.value.withLock(&context) { tree, _ in ProcessRef(process, &tree) }
}

/// Makes `signal` caught, or with 0 and 1 the default and ignored.
private func handle(
    _ signal: Signal, _ handler: UInt64, _ flags: SignalFlags = .restart, in process: borrowing Ref<Process>,
    _ context: inout Sleepable
) {
    process.object.state.withLock(&context) { state, _ in
        do throws(Errno) {
            let thrown = try state.signals.actions.set(
                SignalAction(handler: handler, flags: flags), for: signal, isFirstProcess: false)
            state.throwAwayEverywhere(thrown)
        } catch {
            panic("a test sets an action that there is not")
        }
    }
}

/// First on the process's list.
@inline(never) private func link(_ thread: borrowing Ref<ProgramThread>, _ state: inout ProcessState) {
    var next = exchange(&state.threads.first, with: thread.share())
    thread.object.share.withValue(&state) { $0.next = next.take() }
    state.threads.count += 1
}

@inline(never) private func unlink(_ thread: borrowing Ref<ProgramThread>, _ state: inout ProcessState) {
    let address = thread.address
    var rest = state.threads.first.take()
    while let at = rest.take() {
        var next: Ref<ProgramThread>? = nil
        at.object.share.withValue(&state) { next = $0.next.take() }
        rest = next.take()
        if at.address == address {
            state.threads.count -= 1
            continue
        }
        var first = state.threads.first.take()
        at.object.share.withValue(&state) { $0.next = first.take() }
        state.threads.first = at.share()
    }
}

private func queued(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> (set: SignalSet, records: Int) {
    process.object.state.withLock(&context) { state, _ in (state.signals.pending.set, state.signals.pending.count) }
}

private func flush(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    process.object.state.withLock(&context) { state, _ in state.flushSignals() }
}

private func send(
    _ info: SignalInfo, to member: ProcessRef, thread: Int32? = nil, mustQueue: Bool = false,
    _ context: inout Sleepable
) -> Errno? {
    processTree.value.withLock(&context) { tree, spinning -> Errno? in
        do throws(Errno) {
            try tree.postSignal(info, to: member, thread: thread, mustQueue: mustQueue, &spinning)
            return nil
        } catch {
            return error
        }
    }
}

private func info(_ signal: Signal, _ value: UInt64) -> SignalInfo {
    var info = SignalInfo(signal, .queue)
    info.value = value
    return info
}

// MARK: The queue

@inline(never) private func queueKeepsOrder(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    process.object.state.withLock(&context) { state, _ in
        do throws(Errno) {
            try state.queue(info(.user2, 1), for: nil, mustQueue: false)
            try state.queue(info(.user1, 2), for: nil, mustQueue: false)
            try state.queue(info(.user2, 3), for: nil, mustQueue: false)
            try state.queue(info(.kill, 4), for: nil, mustQueue: false)
            try state.queue(info(.user1, 5), for: nil, mustQueue: false)
        } catch {
            return false
        }
        var isRight = state.signals.pending.count == 4 && state.signals.queuedRecords == 4
        // `SIGKILL` has no record, and others of one signal come oldest first.
        isRight = isRight && state.dequeue(.kill, of: nil)?.code == SignalInfo.Code.none
        isRight = isRight && state.dequeue(.user2, of: nil)?.value == 1 && state.signals.pending.set.contains(.user2)
        isRight = isRight && state.dequeue(.user1, of: nil)?.value == 2
        isRight = isRight && state.dequeue(.user2, of: nil)?.value == 3 && !state.signals.pending.set.contains(.user2)
        isRight = isRight && state.dequeue(.user2, of: nil) == nil && state.dequeue(.user1, of: nil)?.value == 5
        return isRight && state.signals.pending.set.isEmpty && state.signals.queuedRecords == 0
    }
}

@inline(never) private func queueHasALimit(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    process.object.state.withLock(&context) { state, _ in
        var refused: Errno? = nil
        do throws(Errno) {
            for number in 0..<PendingSignals.limit + 2 {
                try state.queue(info(.user1, UInt64(number)), for: nil, mustQueue: false)
            }
            try state.queue(info(.user2, 0), for: nil, mustQueue: true)
        } catch {
            refused = error
        }
        var isRight = refused == .EAGAIN && state.signals.queuedRecords == PendingSignals.limit
            && !state.signals.pending.set.contains(.user2)
        // Those beyond the limit are one, without a record, and told first.
        isRight = isRight && state.dequeue(.user1, of: nil)?.code == SignalInfo.Code.none
        isRight = isRight && state.dequeue(.user1, of: nil)?.value == 0
        state.flushSignals()
        return isRight && state.signals.queuedRecords == 0 && state.signals.pending.count == 0
            && state.signals.pending.set.isEmpty
    }
}

@inline(never) private func queueWithoutMemory(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    process.object.state.withLock(&context) { state, _ in
        var refused: Errno? = nil
        failAllocations(1)
        do throws(Errno) {
            try state.queue(info(.user1, 7), for: nil, mustQueue: false)
            failAllocations(1)
            try state.queue(info(.user2, 8), for: nil, mustQueue: true)
        } catch {
            refused = error
        }
        failAllocations(0)
        let isRight = refused == .EAGAIN && state.signals.pending.count == 0 && state.signals.queuedRecords == 0
            && state.signals.pending.set == SignalSet(.user1)
        return isRight && state.dequeue(.user1, of: nil)?.code == SignalInfo.Code.none
            && state.signals.pending.set.isEmpty
    }
}

/// Far longer than a stack could take one record inside another.
@inline(never) private func longQueueEnds(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> Bool {
    var isRight = true
    for number in 0..<3000 {
        guard let record = Ref(SignalRecord(info(number % 3 == 0 ? .user1 : .user2, 0), for: process.object.serial)) else {
            return false
        }
        var one: Ref<SignalRecord>? = record
        process.object.state.withLock(&context) { state, _ in
            state.withPending(of: nil) { queue, state in
                if let record = one.take() { queue.add(record, &state) }
            }
        }
    }
    process.object.state.withLock(&context) { state, _ in
        state.throwAway(SignalSet(.user1), of: nil)
        isRight = state.signals.pending.count == 2000 && state.signals.pending.set == SignalSet(.user2)
        state.flushSignals()
        isRight = isRight && state.signals.pending.count == 0
    }
    return isRight
}

// MARK: Posting to threads that run

private let senders = 2000

private struct Receiver: Counted, ~Copyable {
    let references = RefCount()
    let process: Ref<Process>
    let index: Int
    let seed: UInt64
    let isDone = Atomic<Bool>(false)
    /// The sum of the values of what was sent to the process, and to this thread alone.
    let taken = Atomic<UInt64>(0)
    let takenAlone = Atomic<UInt64>(0)
    let isReady = Atomic<Bool>(false)
    let spentWrong = Atomic<Bool>(false)
}

/// Takes all that there is for it, as a thread on its way back does.
private func takeAll(_ object: borrowing Receiver, _ name: ListedThread, _ state: inout ProcessState,
                     _ spinning: inout Spinning) {
    while let taken = state.takeSignal(for: name, .none, &spinning) {
        if taken.taking != .handle { object.spentWrong.store(true, ordering: .relaxed) }
        if taken.info.signal == .user2 {
            _ = object.takenAlone.wrappingAdd(taken.info.value, ordering: .relaxed)
        } else {
            _ = object.taken.wrappingAdd(taken.info.value, ordering: .relaxed)
        }
    }
}

/// A thread of the process: it blocks and unblocks at random, and leaves and comes back.
private enum Receive: ThreadBody {
    static func run(_ object: consuming Ref<Receiver>, _ context: inout Sleepable) {
        var random = Random(state: object.object.seed)
        var life: Int32 = 0
        while !object.object.isDone.load(ordering: .acquiring) {
            life += 1
            live(object.object, 200_000 + Int32(object.object.index) * 1000 + life % 1000, &random, &context)
        }
    }

    @inline(never) private static func live(
        _ object: borrowing Receiver, _ id: Int32, _ random: inout Random, _ context: inout Sleepable
    ) {
        guard let thread = Ref(ProgramThread(id: id, of: object.process.share(), mask: .none)) else { return }
        thread.object.runs(as: KernelWorld().currentThread())
        object.process.object.state.withLock(&context) { state, _ in link(thread, &state) }
        object.isReady.store(true, ordering: .releasing)
        // The first thread stays, so that there is always one.
        var steps = object.index == 0 ? UInt64.max : 1 + random.below(200)
        while steps != 0 && !object.isDone.load(ordering: .acquiring) {
            steps -= 1
            let change = random.below(10)
            let mask = SignalSet(low: random.below(2) << 29 | random.below(2) << 1)
            let looks = ownAttention().contains(.signal)
            if looks { clearOwnAttention(.signal) }
            object.process.object.state.withLock(&context) { state, spinning in
                let name = state.name(of: thread)
                // What is sent to this thread alone, `SIGUSR2`, it never blocks.
                if change == 0 { state.changeMask(of: name, to: mask, &spinning) }
                if looks { takeAll(object, name, &state, &spinning) }
            }
            pause(&context)
        }
        object.process.object.state.withLock(&context) { state, spinning in
            let name = state.name(of: thread)
            // What was sent to it alone is its own to take, as long as it is on the list.
            state.changeMask(of: name, to: SignalSet(.user1) | SignalSet(.interrupt), &spinning)
            takeAll(object, name, &state, &spinning)
            thread.object.share.withValue(&state) { $0.isEnding = true }
            _ = state.leave(name, .none, &spinning)
            unlink(thread, &state)
        }
    }
}

/// Sends to the thread with this id. False when there is none, or there are too many.
@inline(never) private func sendAlone(
    _ thread: Int32, _ member: ProcessRef, _ value: UInt64, _ context: inout Sleepable
) -> Bool {
    send(info(.user2, value), to: member, thread: thread, mustQueue: true, &context) == nil
}

@inline(never) private func threadsGetEverything(
    _ process: borrowing Ref<Process>, seed: UInt64, _ context: inout Sleepable
) throws(Errno) -> Bool {
    handle(.user1, 0x1000, in: process, &context)
    handle(.interrupt, 0x1000, in: process, &context)
    handle(.user2, 0x1000, in: process, &context)
    let member = reference(process, &context)
    guard let first = Ref(Receiver(process: process.share(), index: 0, seed: seed)),
          let second = Ref(Receiver(process: process.share(), index: 1, seed: seed &+ 1)),
          let third = Ref(Receiver(process: process.share(), index: 2, seed: seed &+ 2)) else { throw .ENOMEM }
    let one = try spawn(Receive.self, first.share(), "signal 0", priority: 120, &context)
    let two = try spawn(Receive.self, second.share(), "signal 1", priority: 120, &context)
    let three = try spawn(Receive.self, third.share(), "signal 2", priority: 120, &context)
    while !first.object.isReady.load(ordering: .acquiring) { pause(&context) }
    var random = Random(state: seed ^ 0x5555)
    var sent: UInt64 = 0, alone: UInt64 = 0
    var isRight = true
    var number = 0
    while number < senders {
        let value = UInt64(number) + 1
        if random.below(4) == 0 {
            // To the first thread alone, which stays, and whose id is the first it took.
            let isSent = sendAlone(200_001, member, value, &context)
            if isSent {
                alone &+= value
                number += 1
            } else {
                pause(&context)
            }
            continue
        }
        let signal: Signal = random.below(2) == 0 ? .user1 : .interrupt
        if send(info(signal, value), to: member, mustQueue: true, &context) == nil {
            sent &+= value
            number += 1
        } else {
            pause(&context)
        }
    }
    // A thread that the process does not have.
    let isMissed = send(info(.user2, 0), to: member, thread: 1, &context) == .ESRCH
    // Every one arrives, without anybody sending again.
    let deadline = milliseconds(5000)
    func total() -> (UInt64, UInt64) {
        (first.object.taken.load(ordering: .relaxed) &+ second.object.taken.load(ordering: .relaxed)
            &+ third.object.taken.load(ordering: .relaxed), first.object.takenAlone.load(ordering: .relaxed))
    }
    while total() != (sent, alone) && platform.value.now() < deadline { pause(&context) }
    isRight = total() == (sent, alone) && isMissed
    if !isRight { log("    sent \(sent) and \(alone), taken \(total().0) and \(total().1)") }
    first.object.isDone.store(true, ordering: .releasing)
    second.object.isDone.store(true, ordering: .releasing)
    third.object.isDone.store(true, ordering: .releasing)
    one.join(&context)
    two.join(&context)
    three.join(&context)
    isRight = isRight && !first.object.spentWrong.load(ordering: .relaxed)
        && !second.object.spentWrong.load(ordering: .relaxed) && !third.object.spentWrong.load(ordering: .relaxed)
    let left = process.object.state.withLock(&context) { state, _ in
        state.threads.count == 0 && state.signals.queuedRecords == 0 && state.signals.pending.set.isEmpty
    }
    return isRight && left
}

// MARK: Parents and children

/// The `SIGCHLD` that is first on the parent's queue.
private func takeChild(_ parent: borrowing Ref<Process>, _ context: inout Sleepable) -> SignalInfo? {
    parent.object.state.withLock(&context) { state, _ in state.dequeue(.child, of: nil) }
}

private func tellExit(_ child: ProcessRef, _ status: Int32, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, spinning in
        tree.tellOfExit(child, .exited, status: status, &spinning)
    }
}

@inline(never) private func recordFollowsParent(
    _ parent: borrowing Ref<Process>, _ reaper: borrowing Ref<Process>, _ child: borrowing Ref<Process>,
    _ context: inout Sleepable
) -> Bool {
    let one = reference(child, &context), heir = reference(reaper, &context)
    // Ignored by default: nothing is queued.
    tellExit(one, 1, &context)
    var isRight = queued(parent, &context) == (.none, 0)
    handle(.child, 0x1000, in: parent, &context)
    handle(.child, 0x1000, in: reaper, &context)
    tellExit(one, 2, &context)
    tellExit(one, 3, &context)
    // Rewritten in place, and not counted against the limit.
    isRight = isRight && queued(parent, &context) == (SignalSet(.child), 1)
    let told = takeChild(parent, &context)
    isRight = isRight && told?.status == 3 && told?.process == 301 && told?.code == .exited
    isRight = isRight && takeChild(parent, &context) == nil
    tellExit(one, 4, &context)
    processTree.value.withLock(&context) { tree, spinning in tree.withdrawChildSignal(one, &spinning) }
    isRight = isRight && queued(parent, &context) == (.none, 0)
    tellExit(one, 5, &context)
    processTree.value.withLock(&context) { tree, spinning in
        tree.moveChildSignal(one, to: heir, &spinning)
        one.withObject(&tree) { process, tree in process.links.withValue(&tree) { $0.parent = heir } }
    }
    isRight = isRight && queued(parent, &context) == (.none, 0) && queued(reaper, &context) == (.none, 0)
    tellExit(one, 6, &context)
    isRight = isRight && takeChild(reaper, &context)?.status == 6
    tellExit(one, 7, &context)
    // The heir begins to exit: its queue is emptied, and it takes no more.
    processTree.value.withLock(&context) { tree, spinning in
        heir.withObject(&tree) { process, tree in
            process.state.withLock(&spinning) { state, _ in
                process.advance(to: .exiting, &tree, &state)
                state.flushSignals()
            }
        }
    }
    tellExit(one, 8, &context)
    return isRight && queued(reaper, &context) == (.none, 0)
}

private struct StopWaiter: Counted, ~Copyable {
    let references = RefCount()
    let parent: Ref<Process>
    let child: Ref<Process>
    let isAwake = Atomic<Bool>(false)
}

/// Sleeps on the parent's list until the child is stopped.
private enum AwaitStop: ThreadBody {
    static func run(_ object: consuming Ref<StopWaiter>, _ context: inout Sleepable) {
        do throws(Errno) {
            let _: Bool = try processTree.value.wait(
                on: object.object.parent.object.children, &context, reason: "stopped", deadline: milliseconds(5000)
            ) { _, spinning in
                object.object.child.object.state.withLock(&spinning) { state, _ in state.isStopped ? true : nil }
            }
            object.object.isAwake.store(true, ordering: .releasing)
        } catch {}
    }
}

@inline(never) private func stopsAndContinues(
    _ parent: borrowing Ref<Process>, _ child: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) -> Bool {
    handle(.child, 0x1000, in: parent, &context)
    let one = reference(child, &context)
    guard let thread = Ref(ProgramThread(id: 100_301, of: child.share(), mask: .none)) else { throw .ENOMEM }
    child.object.state.withLock(&context) { state, spinning in
        link(thread, &state)
        // As while it waits in `vfork`.
        _ = state.park(state.name(of: thread), .none, &spinning)
    }
    guard let waiter = Ref(StopWaiter(parent: parent.share(), child: child.share())) else { throw .ENOMEM }
    let handleOfWaiter = try spawn(AwaitStop.self, waiter.share(), "stopwait", priority: 120, &context)
    sleepThread(until: milliseconds(2), &context)
    var isRight = !waiter.object.isAwake.load(ordering: .acquiring)
    // All threads are parked: the sender takes the stop, and tells the parent.
    isRight = isRight && send(SignalInfo(.stop, .user), to: one, &context) == nil
    handleOfWaiter.join(&context)
    isRight = isRight && waiter.object.isAwake.load(ordering: .acquiring)
    isRight = isRight && child.object.state.withLock(&context) { state, _ in
        state.isStopped && state.stopped?.isParentTold == true && state.signals.pending.set.isEmpty
    }
    isRight = isRight && queued(parent, &context) == (SignalSet(.child), 1)
    // A second stop does nothing.
    isRight = isRight && send(SignalInfo(.terminalStop, .user), to: one, &context) == nil
    isRight = isRight && child.object.state.withLock(&context) { state, _ in
        state.stopped?.signal == .stop && state.signals.pending.set.isEmpty
    }
    isRight = isRight && send(SignalInfo(.resume, .user), to: one, &context) == nil
    isRight = isRight && child.object.state.withLock(&context) { state, _ in !state.isStopped && state.isContinued }
    // Rewritten in place.
    let continued = takeChild(parent, &context)
    isRight = isRight && continued?.code == .continued && continued?.status == Signal.resume.rawValue
    isRight = isRight && takeChild(parent, &context) == nil

    // A stop withdraws the report of a continue that nobody has collected.
    isRight = isRight && send(SignalInfo(.stop, .user), to: one, &context) == nil
    isRight = isRight && send(SignalInfo(.resume, .user), to: one, &context) == nil
    isRight = isRight && queued(parent, &context) == (SignalSet(.child), 1)
    handle(.child, 0x1000, .noChildStop, in: parent, &context)
    isRight = isRight && send(SignalInfo(.stop, .user), to: one, &context) == nil
    isRight = isRight && queued(parent, &context) == (.none, 0)
    isRight = isRight && child.object.state.withLock(&context) { state, _ in !state.isContinued && state.isStopped }

    // `SIGKILL` makes it go on, and nobody hears of that.
    isRight = isRight && send(SignalInfo(.kill, .user), to: one, &context) == nil
    isRight = isRight && child.object.state.withLock(&context) { state, _ in
        !state.isStopped && !state.isContinued && state.signals.pending.set == SignalSet(.kill)
    }
    isRight = isRight && queued(parent, &context) == (.none, 0)
    // A signal to the group is counted.
    processTree.value.withLock(&context) { tree, spinning in
        do throws(Errno) {
            try tree.postSignal(SignalInfo(.windowSize, .kernel), to: one, toGroup: true, &spinning)
        } catch {}
    }
    child.object.state.withLock(&context) { state, spinning in
        isRight = isRight && state.groupSignals == 1
        state.flushSignals()
        unlink(thread, &state)
    }
    return isRight
}

// MARK: All of it

private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

private func outstandingIsAsBefore(_ before: (frames: UInt64, items: UInt64), _ context: inout Sleepable) -> Bool {
    var after = before
    for _ in 0..<200 {
        finishDropped(&context)
        after = outstanding()
        if after.frames == before.frames && after.items == before.items { return true }
        sleepThread(until: milliseconds(10), &context)
    }
    log("    left: \(after.frames) frames and \(after.items) items, before \(before.frames) and \(before.items)")
    return false
}

/// Ends what a process still has. It goes to *zombie*.
@inline(never) private func end(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    flush(process, &context)
    processTree.value.withLock(&context) { tree, spinning in
        process.object.state.withLock(&spinning) { state, _ in
            if process.object.stage == .alive { process.object.advance(to: .exiting, &tree, &state) }
        }
    }
    empty(process, &context)
}

@inline(never) private func signalsOnce(
    _ top: borrowing Use<Vnode>, seed: UInt64, _ context: inout Sleepable
) throws(Errno) -> (queue: Bool, threads: Bool, record: Bool, stops: Bool) {
    guard let session = Ref(Session(id: 2)), let group = Ref(ProcessGroup(id: 2, session: session.share())) else {
        throw .ENOMEM
    }
    // Not orphaned: a terminal may stop it.
    processTree.value.withLock(&context) { tree, _ in group.object.links.withValue(&tree) { $0.parentsOutside = 1 } }
    let parent = try newProcess(300, nil, group, top, &context)
    let parentRef = reference(parent, &context)
    let child = try newProcess(301, parentRef, group, top, &context)
    let reaper = try newProcess(302, nil, group, top, &context)
    var isQueueRight = queueKeepsOrder(child, &context)
    isQueueRight = queueHasALimit(child, &context) && isQueueRight
    isQueueRight = queueWithoutMemory(child, &context) && isQueueRight
    isQueueRight = longQueueEnds(child, &context) && isQueueRight
    let isThreadsRight = try threadsGetEverything(child, seed: seed, &context)
    let isStopsRight = try stopsAndContinues(parent, child, &context)
    flush(parent, &context)
    handle(.child, 0, in: parent, &context)
    let isRecordRight = recordFollowsParent(parent, reaper, child, &context)
    end(child, &context)
    end(parent, &context)
    end(reaper, &context)
    return (isQueueRight, isThreadsRight, isRecordRight, isStopsRight)
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testSignals(seed: UInt64, _ context: inout Sleepable) {
    do throws(Errno) {
        let mount = try mountTmpFs(Options(), on: nil, number: 91, &context)
        let top = try tmpFsRoot(mount.object, &context)
        // Once to fill what stays, such as the zones' first pages.
        var result = try signalsOnce(top, seed: seed, &context)
        finishDropped(&context)
        while reapedThreads() < endedThreads() { sleepThread(until: milliseconds(1), &context) }
        let before = outstanding()
        let again = try signalsOnce(top, seed: seed &+ 7, &context)
        result = (result.queue && again.queue, result.threads && again.threads, result.record && again.record,
                  result.stops && again.stops)
        report("pending signals are queued, limited and thrown away", result.queue)
        report("every signal reaches a thread that does not block it", result.threads)
        report("the SIGCHLD record is on its parent's queue or on none", result.record)
        report("stops and continues tell the parent", result.stops)
        report("nothing is left of signals", outstandingIsAsBefore(before, &context))
        top.end(&context)
        finishDropped(&context)
        try removeMount(mount, isForced: true, &context)
    } catch {
        log("    error \(error.rawValue)")
        report("signals", false)
    }
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
