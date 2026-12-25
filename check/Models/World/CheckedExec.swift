// SPDX-License-Identifier: BSD-2-Clause
//
// What the code of `threads` needs of the checker's world, over its `switchTo`, `idleWait`
// and `afterInterrupt`.
//
// Threads and CPUs are made with `makeThread` and `makeCPU`, timers with `makeTimer`, all in
// the setup closure. A thread's handle is its number in the model plus one, doubled, so it
// is even and not `none`. Time is a number that only timers move: a CPU that sets its timer
// gets an interrupt some time later, and `timerFires`, in its handler, lets the time pass
// to what the timer was set to.
//
// The world also checks what must hold at every step (docs/lld/threads.md, Tests):
//
// - No thread is in two run queues, and a queued thread is in the list of its priority. A
//   queue is changed only by stores to its words and to `queuedOn`. Each such store is
//   checked to be made under a run-queue lock, and every release of one walks the queues
//   that nobody holds. So no change is left unlooked at.
// - No thread runs on two CPUs. A thread runs only by `switchTo`, which the checker fails if
//   the thread still runs elsewhere. A pick of such a thread is failed here, before the
//   kernel's own precondition would end the process.
// - Priorities and lenders agree, at every release of the lending lock, under which alone
//   they change.
//
// The kernel's preconditions end the whole test process, so where a planted bug would reach
// one, the world fails the execution just before.
import Check
import Core
import KernelFoundation

/// The words of `threads` that the world does something for. The number is that of the
/// thread, of the CPU or of the timer, in the order made.
enum ExecRole: Equatable {
    case onCpu(Int), queuedOn(Int), wait(Int), attention(Int), priority(Int), isListed(Int), blockedOn(Int)
    case queueCount(Int)
    /// A word of the list of a run queue.
    case queueWord
    case home(Int), isArmed(Int), phase(Int)
}

/// The values of the words of `threads`, for the checks, which read them without a step.
private struct Seen {
    var state: [Ghost] = []
    var onCpu: [Check.Atomic<UInt64>] = []
    var queuedOn: [Check.Atomic<UInt64>] = []
    var wait: [Check.Atomic<UInt64>] = []
    var attention: [Check.Atomic<UInt64>] = []
    var basePriority: [Ghost] = []
    var priority: [Check.Atomic<UInt64>] = []
    var runNext: [Check.Plain<UInt64>] = []
    var runPrevious: [Check.Plain<UInt64>] = []
    var queuedPriority: [Check.Plain<UInt64>] = []
    var isListed: [Check.Plain<UInt64>] = []
    var blockedOn: [Check.Plain<UInt64>] = []
    var lendsTo: [Check.Plain<UInt64>] = []
    var firstLender: [Check.Plain<UInt64>] = []
    var lenderNext: [Check.Plain<UInt64>] = []
    /// By CPU times 64, plus the list.
    var heads: [Check.Plain<UInt64>] = []
    var count: [Check.Atomic<UInt64>] = []
    var occupied: [Check.Plain<UInt64>] = []
    /// By timer: threads' own and others, in the order made.
    var isArmed: [Check.Plain<UInt64>] = []
}

final class ExecParts {
    var threads: [UInt64: UnsafeMutablePointer<ThreadCore<CheckedWorld>>] = [:]
    var timers: [UInt64: UnsafeMutablePointer<TimerNode<CheckedWorld>>] = [:]
    var cpus: [UnsafeMutablePointer<CpuExec<CheckedWorld>>] = []
    var lending: UnsafeMutablePointer<Lending<CheckedWorld>>?
    /// By CPU: when its timer fires. All ones: off.
    var deadlines: [Ghost] = []
    /// By CPU: the kinds of the interrupts sent and not yet looked at.
    var kinds: [Ghost] = []
    var clock: Ghost?
    var random: [UInt64] = []
    var onExit: (ThreadRef) -> Void = { _ in }
    var onFire: (TimerRef) -> Void = { _ in }
    /// The registers of a thread are saved on its stack.
    var onSave: (ThreadRef) -> Void = { _ in }

    /// Threads in the order made, which is the number of their words.
    var order: [ThreadRef] = []
    var index: [UInt64: Int] = [:]
    /// The number of each node: its thread's or its own reference.
    var nodes: [TimerRef] = []
    /// By thread and by timer: 1 while somebody makes it ready, or has marked it stopping.
    var readying: [Ghost] = []
    var stopping: [Ghost] = []
    var sleepLocks: [UInt64: Check.Atomic<UInt64>] = [:]
    var sleepWords: [Check.Atomic<UInt64>] = []
    fileprivate var seen = Seen()

    // What a thread or CPU is doing. All of it follows from what a thread has done, so it is
    // part of the state without being a location.
    var held: [Int: [CheckedWorld.LockKind]] = [:]
    var fenced: Set<Int> = []
    /// Has just stored none into an `onCpu`.
    var left: Set<Int> = []
    var handingOver: Set<Int> = []
    /// By thread number: what it last read of a `queued on` under no queue's lock.
    var lastQueuedOn: [Int: UInt64] = [:]
    /// How often a thread was taken from another CPU's queue.
    var taken: Ghost?
    var onQueueMoved: () -> Void = {}
    /// For the paths that a model asserts, and no part of the state: how often a thread, by
    /// number, began to wait for a sleep lock, and how often a CPU waited for an interrupt.
    var blocks: [Int: Int] = [:]
    var waits: [Int: Int] = [:]
    /// The same, by thread number: how often it was woken from a wait list.
    var woken: [Int: Int] = [:]
    var inHandler: Set<Int> = []
    var inFire: Set<Int> = []
    /// By thread number, of the one that runs: whom it posts to, and what a planted bug of
    /// `post` or `wait` has looked at too early or not yet done.
    var posting: [Int: Int] = [:]
    var earlyOnCpu: [Int: UInt64] = [:]
    var earlyAttention: [Int: UInt64] = [:]
    var lateBits: [Int: UInt64] = [:]

    /// See `Model.atDrop`.
    func drop() {
        for thread in threads.values {
            thread.deinitialize(count: 1)
            thread.deallocate()
        }
        for timer in timers.values {
            timer.deinitialize(count: 1)
            timer.deallocate()
        }
        for cpu in cpus {
            cpu.deinitialize(count: 1)
            cpu.deallocate()
        }
        lending?.deinitialize(count: 1)
        lending?.deallocate()
        (threads, timers, cpus, lending) = ([:], [:], [], nil)
        (deadlines, kinds, clock, random, readying, stopping, taken) = ([], [], nil, [], [], [], nil)
        (onExit, onFire, onSave, onQueueMoved) = ({ _ in }, { _ in }, { _ in }, {})
        (order, index, nodes, sleepLocks, sleepWords, seen) = ([], [:], [], [:], [], Seen())
        (held, fenced, left, handingOver, lastQueuedOn) = ([:], [], [], [], [:])
        (blocks, waits, woken) = ([:], [:], [:])
        (inHandler, inFire) = ([], [])
        (posting, earlyOnCpu, earlyAttention, lateBits) = ([:], [:], [:], [:])
    }

    func asked(_ cpu: Int) -> Ghost? { cpu < kinds.count ? kinds[cpu] : nil }

    /// The words that only one CPU uses with interrupts masked, or that nothing changes once
    /// the threads run, or that nothing decides by. Each access of another word is a point
    /// where the other CPUs may act; of these it need not be, and the models are far smaller
    /// for it. `last cpu` is a hint that is read here as its newest value only: no model sees
    /// a waker place a thread by an old one. A thread's timer's `home` is read by the thread
    /// alone; that of another timer holds the bit that `stop` waits for.
    func quiet(_ name: String, _ number: Int, _ initial: UInt64, _ model: Model, allBound: Bool) -> Ghost? {
        switch name {
        case "is idle" where allBound: break
        case "state", "reason", "pin count", "needs reschedule", "bound to", "idle thread", "is scheduling", "last cpu",
             "base priority": break
        case "home" where nodes[number].thread != nil: break
        default: return nil
        }
        let ghost = model.ghost(initial)
        if name == "state" { seen.state.append(ghost) }
        if name == "base priority" { seen.basePriority.append(ghost) }
        return ghost
    }

    func made(word: Check.Atomic<UInt64>, _ name: String, _ number: Int) -> ExecRole? {
        switch name {
        case "on cpu":
            seen.onCpu.append(word)
            return .onCpu(number)
        case "queued on":
            seen.queuedOn.append(word)
            return .queuedOn(number)
        case "wait":
            seen.wait.append(word)
            return .wait(number)
        case "attention":
            seen.attention.append(word)
            return .attention(number)
        case "priority":
            seen.priority.append(word)
            return .priority(number)
        case "queue count":
            seen.count.append(word)
            return .queueCount(number)
        case "home": return .home(number)
        case "sleep lock": sleepWords.append(word)
        default: break
        }
        return nil
    }

    func made(plain: Check.Plain<UInt64>, _ name: String, _ number: Int) -> ExecRole? {
        switch name {
        case "run next":
            seen.runNext.append(plain)
            return .queueWord
        case "run previous":
            seen.runPrevious.append(plain)
            return .queueWord
        case "queued priority":
            seen.queuedPriority.append(plain)
            return .queueWord
        case "list head":
            seen.heads.append(plain)
            return .queueWord
        case "list tail": return .queueWord
        case "occupied lists":
            seen.occupied.append(plain)
            return .queueWord
        case "is listed":
            seen.isListed.append(plain)
            return .isListed(number)
        case "blocked on":
            seen.blockedOn.append(plain)
            return .blockedOn(number)
        case "lends to": seen.lendsTo.append(plain)
        case "first lender": seen.firstLender.append(plain)
        case "lender next": seen.lenderNext.append(plain)
        case "is armed":
            seen.isArmed.append(plain)
            return .isArmed(number)
        case "phase": return .phase(number)
        default: break
        }
        return nil
    }
}

extension CheckedWorld {
    /// Before anything else of this file. `random` are the numbers that `random()` may give,
    /// of which the model takes one at each call: none, and random preemption is off.
    public func makeExec(random: [UInt64] = [], exited: @escaping (ThreadRef) -> Void = { _ in },
                         fired: @escaping (TimerRef) -> Void = { _ in },
                         saved: @escaping (ThreadRef) -> Void = { _ in }) {
        let parts = ExecParts()
        exec = parts
        parts.clock = model.ghost()
        parts.taken = model.ghost()
        parts.random = random
        parts.onExit = exited
        parts.onFire = fired
        parts.onSave = saved
        parts.lending = .allocate(capacity: 1)
        parts.lending!.initialize(to: Lending(self))
    }

    public static func ref(_ thread: Int) -> ThreadRef { ThreadRef(UInt64(thread + 1) * 2) }
    public static func number(_ thread: ThreadRef) -> Int { Int(thread.rawValue / 2) - 1 }

    /// A thread that runs when it is switched to, or as the first of a CPU. A model may begin
    /// in the middle: `runsOn` is the CPU that it is the first thread of, `queuedOn` the CPU
    /// in whose run queue it is, and `idleOf` the CPU whose idle thread it is.
    public func makeThread(_ name: String, priority: UInt8 = 120, boundTo cpu: Int? = nil, runsOn: Int? = nil,
                           queuedOn: Int? = nil, idleOf: Int? = nil, lastCpu: Int? = nil,
                           mayRemain: (() -> Bool)? = nil, _ body: @escaping () -> Void) -> ThreadRef {
        let parts = exec!
        precondition(!allAreBound || cpu != nil || idleOf != nil, "a thread that is bound to no CPU")
        let thread = Self.ref(model.stoppedThread(name, mayRemain: mayRemain, body))
        let number = parts.order.count
        parts.order.append(thread)
        parts.index[thread.rawValue] = number
        parts.readying.append(model.ghost())
        parts.nodes.append(TimerRef(of: thread))
        parts.stopping.append(model.ghost())
        if let last = lastCpu ?? runsOn ?? idleOf { presets["last cpu#\(number)"] = CpuField.of(last) }
        if let runsOn {
            presets["on cpu#\(number)"] = CpuField.of(runsOn)
            presets["state#\(number)"] = ThreadState.running.rawValue
            if idleOf == nil { presets["running priority#\(runsOn)"] = UInt64(priority) }
        }
        if let idleOf {
            presets["idle thread#\(idleOf)"] = thread.rawValue
            presets["is scheduling#\(idleOf)"] = 1
            if runsOn != nil { presets["is idle#\(idleOf)"] = 1 }
        }
        if let queuedOn {
            let list = Int(priority) / 4
            precondition(presets["list head#\(queuedOn * 64 + list)"] == nil, "one thread a list to begin with")
            presets["queued on#\(number)"] = CpuField.of(queuedOn)
            presets["queued priority#\(number)"] = UInt64(priority)
            presets["list head#\(queuedOn * 64 + list)"] = thread.rawValue
            presets["list tail#\(queuedOn * 64 + list)"] = thread.rawValue
            presets["queue count#\(queuedOn)", default: 0] += 1
            presets["occupied lists#\(queuedOn)", default: 0] |= 1 << UInt64(list)
        }
        let place = UnsafeMutablePointer<ThreadCore<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: ThreadCore(self, priority: priority, boundTo: cpu))
        parts.threads[thread.rawValue] = place
        return thread
    }

    @discardableResult
    public func makeCPU(first: ThreadRef) -> Int {
        let cpu = model.makeCPU(first: Self.number(first))
        precondition(cpu == exec!.cpus.count, "every CPU is made here")
        let place = UnsafeMutablePointer<CpuExec<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: CpuExec(self))
        exec!.cpus.append(place)
        exec!.deadlines.append(model.ghost(.max))
        exec!.kinds.append(model.ghost())
        return cpu
    }

    /// A timer that is no thread's, whose home is that CPU's lock.
    public func makeTimer(home: Int) -> TimerRef {
        presets["home#\(made["home", default: 0])"] = CpuField.of(home)
        let timer = TimerRef(UInt64(exec!.timers.count + 1) * 2)
        exec!.nodes.append(timer)
        exec!.stopping.append(model.ghost())
        let place = UnsafeMutablePointer<TimerNode<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: TimerNode(self))
        exec!.timers[timer.rawValue] = place
        return timer
    }

    /// In a CPU's handler: false when its timer is off. Otherwise the time is at least what
    /// it was set to, and it is off.
    public func timerFires() -> Bool {
        let deadline = exec!.deadlines[model.currentCPU()]
        let at = deadline.load()
        guard at != .max else { return false }
        deadline.store(.max)
        exec!.clock!.store(max(exec!.clock!.load(), at))
        return true
    }

    public var timerIsSet: Bool { exec!.deadlines[model.currentCPU()].load() != .max }

    /// The kinds of interrupt that were sent to this CPU, which are now looked at.
    public func takeKinds() -> InterCpuSet {
        let asked = exec!.kinds[model.currentCPU()]
        let kinds = asked.load()
        asked.store(0)
        return InterCpuSet(rawValue: UInt8(kinds))
    }

    /// Around a model's interrupt handler: some planted bugs tell code of a handler apart.
    public func handling(_ body: () -> Void) {
        let thread = model.currentThread()
        exec!.inHandler.insert(thread)
        body()
        exec!.inHandler.remove(thread)
    }

    /// `body` runs when `setPriority` finds, under the lock of a queue, that the thread has
    /// left that queue since it looked.
    public func watchQueueMoves(_ body: @escaping () -> Void) { exec!.onQueueMoved = body }

    /// What the lending code knows the lock by, whose word is the `index`th made.
    public func names(sleepLock index: Int, _ number: UInt64) { exec!.sleepLocks[number] = exec!.sleepWords[index] }

    // MARK: Looking, without a step

    public func state(_ thread: ThreadRef) -> UInt64 { exec!.seen.state[exec!.index[thread.rawValue]!].value }
    /// The state alone, without the mask.
    public func waitState(_ thread: ThreadRef) -> UInt64 { WaitState.state(waitWord(thread)) }
    public func waitWord(_ thread: ThreadRef) -> UInt64 { exec!.seen.wait[exec!.index[thread.rawValue]!].value }
    public func priority(_ thread: ThreadRef) -> UInt64 { exec!.seen.priority[exec!.index[thread.rawValue]!].value }
    public func queuedPriority(_ thread: ThreadRef) -> UInt64 {
        exec!.seen.queuedPriority[exec!.index[thread.rawValue]!].value
    }
    public func queuedOn(_ thread: ThreadRef) -> Int? { CpuField.cpu(exec!.seen.queuedOn[exec!.index[thread.rawValue]!].value) }
    public func onCpu(_ thread: ThreadRef) -> Int? { CpuField.cpu(exec!.seen.onCpu[exec!.index[thread.rawValue]!].value) }
    public func timesBlocked(_ thread: ThreadRef) -> Int { exec!.blocks[exec!.index[thread.rawValue]!, default: 0] }
    public func timesWoken(_ thread: ThreadRef) -> Int { exec!.woken[exec!.index[thread.rawValue]!, default: 0] }
    public func timesWaited(cpu: Int) -> Int { exec!.waits[cpu, default: 0] }
    public func lenders(_ thread: ThreadRef) -> Int {
        let parts = exec!
        return parts.order.indices.count { parts.seen.lendsTo[$0].value == thread.rawValue }
    }
    /// Whether a thread lends for that lock.
    public func isAwaited(_ lock: UInt64) -> Bool { exec!.seen.blockedOn.contains { $0.value == lock } }
    public func isListed(_ thread: ThreadRef) -> Bool { exec!.seen.isListed[exec!.index[thread.rawValue]!].value != 0 }
    public func isArmed(_ timer: TimerRef) -> Bool { exec!.seen.isArmed[exec!.nodes.firstIndex(of: timer)!].value != 0 }

    /// Ends the execution here: `expect` records, and the step gives the search the turn,
    /// which it does not give back.
    public func abandon(_ why: String) {
        model.expect(false, why)
        model.step("abandoned")
    }

    /// What must hold of the run queues that nobody is changing. Nil when it does.
    public func queuesAreWrong(releasing: Int? = nil, atEnd: Bool = false) -> String? {
        let parts = exec!
        var isHeld = [Bool](repeating: false, count: parts.cpus.count)
        for locks in parts.held.values {
            for case .runQueue(let cpu) in locks where cpu != releasing { isHeld[cpu] = true }
        }
        var found: Set<UInt64> = []
        for cpu in parts.cpus.indices where !isHeld[cpu] {
            var count = 0
            var occupied: UInt64 = 0
            for list in 0..<64 {
                var at = parts.seen.heads[cpu * 64 + list].value
                var previous: UInt64 = 0
                while at != 0 {
                    let thread = parts.index[at]!
                    count += 1
                    occupied |= 1 << UInt64(list)
                    if count > parts.order.count { return "the queue of CPU \(cpu) goes round" }
                    if !found.insert(at).inserted { return "thread \(thread) is in two run queues, or twice in one" }
                    if parts.seen.runPrevious[thread].value != previous { return "the queue of CPU \(cpu) is broken" }
                    if CpuField.cpu(parts.seen.queuedOn[thread].value) != cpu {
                        return "thread \(thread) is in the queue of CPU \(cpu), and does not say so"
                    }
                    if parts.seen.queuedPriority[thread].value >> 2 != UInt64(list) {
                        return "thread \(thread) is in the list of another priority than it was inserted under"
                    }
                    // Between a change of a priority and the move it differs.
                    if atEnd, parts.seen.priority[thread].value != parts.seen.queuedPriority[thread].value {
                        return "thread \(thread) is left in the list of a priority that it no longer has"
                    }
                    let on = CpuField.cpu(parts.seen.onCpu[thread].value)
                    if on != nil, on != cpu { return "thread \(thread) runs on CPU \(on!) and is queued on CPU \(cpu)" }
                    previous = at
                    at = parts.seen.runNext[thread].value
                }
            }
            if parts.seen.count[cpu].value != UInt64(count) { return "the count of CPU \(cpu)'s queue is wrong" }
            if parts.seen.occupied[cpu].value != occupied { return "the bitmap of CPU \(cpu)'s queue is wrong" }
        }
        return nil
    }

    /// Every priority is the best of its own and its lenders', and whoever lends to a thread
    /// waits for a lock that the thread holds.
    private func lendingIsWrong() -> String? {
        let parts = exec!
        var lenders = 0
        for (number, thread) in parts.order.enumerated() {
            var priority = parts.seen.basePriority[number].value
            var at = parts.seen.firstLender[number].value
            while at != 0 {
                let lender = parts.index[at]!
                lenders += 1
                if lenders > parts.order.count { return "a list of lenders goes round" }
                if parts.seen.lendsTo[lender].value != thread.rawValue { return "thread \(lender) lends to another" }
                let lock = parts.seen.blockedOn[lender].value
                guard let word = parts.sleepLocks[lock] else { return "thread \(lender) lends, and waits for nothing" }
                if word.value != thread.rawValue | 1 {
                    return "thread \(lender) lends to thread \(number), which its lock's word does not name as contested owner"
                }
                priority = min(priority, parts.seen.priority[lender].value)
                at = parts.seen.lenderNext[lender].value
            }
            if parts.seen.priority[number].value != priority {
                return "the priority of thread \(number) is \(parts.seen.priority[number].value) and should be \(priority)"
            }
        }
        let waiting = parts.order.indices.filter { parts.seen.blockedOn[$0].value != 0 }.count
        if waiting != lenders { return "a thread that waits for a sleep lock lends to nobody" }
        return nil
    }

    func releasing(_ kind: LockKind) {
        switch kind {
        case .runQueue(let cpu):
            if let why = queuesAreWrong(releasing: cpu) { model.expect(false, why) }
        case .lending:
            if let why = lendingIsWrong() { model.expect(false, why) }
            exec!.handingOver.remove(model.currentThread())
        default: break
        }
    }

    private func holdsQueue() -> Bool {
        exec!.held[model.currentThread()]?.contains { if case .runQueue = $0 { true } else { false } } ?? false
    }

    private func holdsTimers() -> Bool {
        exec!.held[model.currentThread()]?.contains { if case .timers = $0 { true } else { false } } ?? false
    }

    // MARK: The words of `threads`, and the bugs planted in them

    func load(_ role: ExecRole, _ atomic: Check.Atomic<UInt64>, _ order: LoadOrder) -> UInt64 {
        var order = order
        let parts = exec!
        if order == .sequentiallyConsistent {
            let me = model.currentThread()
            switch role {
            case .onCpu(let number) where parts.posting[me] == number:
                // The last look of `post`, and not where `makeReady` begins.
                parts.posting[me] = nil
                return parts.earlyOnCpu.removeValue(forKey: me) ?? atomic.load(ordering: order.checked)
            case .attention:
                if let early = parts.earlyAttention.removeValue(forKey: me) { return early }
            default: break
            }
        }
        // `takeFromOther`: the only load of another CPU's count.
        if allAreBound, case .queueCount(let cpu) = role, cpu != model.currentCPU() { return 0 }
        switch role {
        case .onCpu(let number) where order == .sequentiallyConsistent && !holdsQueue():
            // Where `makeReady` begins: the only such load.
            let thread = parts.order[number], state = ThreadState(rawValue: self.state(thread))
            if queuedOn(thread) != nil { abandon("thread \(number) is made ready while it is in a run queue") }
            if state != .waiting && state != .ready { abandon("thread \(number) is made ready while it is \(state!)") }
            if parts.readying[number].load() != 0 { abandon("thread \(number) is made ready by two at once") }
            parts.readying[number].store(1)
            let value = atomic.load(ordering: order.checked)
            // Planted: `makeReady` ignores it.
            return model.mutated("ignored by makeReady") ? 0 : value
        case .queuedOn where order == .sequentiallyConsistent:
            // Planted: `setPriority` looks without sequential consistency.
            if model.mutated("queued on read relaxed") { order = .relaxed }
        default: break
        }
        var value = atomic.load(ordering: order.checked)
        switch role {
        case .queuedOn where order == .sequentiallyConsistent || !holdsQueue():
            parts.lastQueuedOn[model.currentThread()] = value
        case .queuedOn where parts.held[model.currentThread()]?.contains(.lending) == true:
            if parts.lastQueuedOn[model.currentThread()] != value { parts.onQueueMoved() }
        case .onCpu(let number) where order == .acquiring:
            // Planted: it is not looked at when work is taken.
            if model.mutated("on cpu ignored when taking") { value = 0 }
            // A pick from the CPU's own queue: the kernel's precondition is next.
            let cpu = model.currentCPU()
            let own = parts.held[model.currentThread()]?.last == .runQueue(cpu)
            if own, value != CpuField.none, value != CpuField.of(cpu) {
                abandon("thread \(number) is picked while it runs on another CPU")
            }
        case .queueCount(let cpu) where order == .sequentiallyConsistent && cpu == model.currentCPU():
            let thread = model.currentThread()
            // Planted: the last look of `finishSwitch` is left out.
            if parts.left.remove(thread) != nil, model.mutated("no last look") { return 0 }
            // Planted: the idle thread does not look at its own queue, and with it not at
            // what it was asked.
            if parts.fenced.remove(thread) != nil {
                if model.mutated("own queue not looked at") {
                    parts.cpus[cpu].pointee.needsReschedule.store(0, .relaxed)
                    return 0
                }
            }
        case .home where holdsTimers() && !parts.inHandler.contains(model.currentThread()):
            // Planted: `stop` does not see that `fire` runs, and so does not wait.
            if model.mutated("stop does not wait") { value &= (1 << 32) - 1 }
        case .wait(let number):
            // Planted: the bit is set only now.
            if let bits = parts.lateBits.removeValue(forKey: model.currentThread()) {
                _ = parts.seen.attention[number].bitwiseOr(bits, ordering: .sequentiallyConsistent)
            }
        default: break
        }
        return value
    }

    /// `post` begins, if the thread is another's: the only other `or` is a thread's own.
    func orAttention(_ number: Int, _ atomic: Check.Atomic<UInt64>, _ bits: UInt64, _ order: UpdateOrder) -> UInt64 {
        let parts = exec!, me = model.currentThread()
        if number != me {
            parts.posting[me] = number
            // Planted: `post` looks where the thread runs before it sets the bit.
            if model.mutated("on cpu looked at first") {
                parts.earlyOnCpu[me] = parts.seen.onCpu[number].load(ordering: .sequentiallyConsistent)
            }
            // Planted: `post` looks at the wait before it sets the bit.
            if model.mutated("bit set after the wait is looked at") {
                parts.lateBits[me] = bits
                return 0
            }
        }
        return atomic.bitwiseOr(bits, ordering: order.checked).oldValue
    }

    func store(_ role: ExecRole, _ atomic: Check.Atomic<UInt64>, _ value: UInt64, _ order: StoreOrder) {
        var order = order
        let parts = exec!, thread = model.currentThread()
        var value = value
        switch role {
        case .wait(let number) where WaitState.state(value) == WaitState.waiting.rawValue:
            // Planted: the wait for a sleep lock is one that signals end.
            if parts.seen.blockedOn[number].value != 0, model.mutated("sleep lock waits for signals") {
                value = WaitState.waiting(endsFor: EndsFor.signals.bits)
            }
            // Planted: `wait` looks at its bits before it has said that it waits.
            if WaitState.mask(value) != 0, model.mutated("attention looked at before the wait is stored") {
                parts.earlyAttention[thread] = parts.seen.attention[number].load(ordering: .sequentiallyConsistent)
            }
        case .onCpu where value != CpuField.none:
            // Planted: `reschedule` stores it without order.
            if model.mutated("on cpu stored relaxed") { order = .relaxed }
        case .onCpu where value == CpuField.none:
            parts.left.insert(thread)
            // Planted: cleared without releasing.
            if model.mutated("on cpu cleared relaxed") { order = .relaxed }
        case .queuedOn(let number):
            model.expect(holdsQueue(), "queued on is written without a run queue's lock")
            // Taken out of the queue of another CPU: an idle one takes it.
            if value == CpuField.none, parts.held[thread]?.last != .runQueue(model.currentCPU()),
               case .runQueue = parts.held[thread]?.last {
                parts.taken!.store(parts.taken!.load() + 1)
                if parts.taken!.value > takings {
                    model.prune()
                }
            }
            if value != CpuField.none { parts.readying[number].store(0) }
        case .queueCount:
            model.expect(holdsQueue(), "a run queue is changed without its lock")
        case .priority(let number):
            // Planted: the old owner's priority is not worked out again.
            if parts.handingOver.contains(thread), parts.order[number] == currentThread(),
               model.mutated("old owner not worked out again") {
                return
            }
        default: break
        }
        atomic.store(value, ordering: order.checked)
    }

    func compareExchange(_ role: ExecRole, _ atomic: Check.Atomic<UInt64>, _ expected: UInt64, _ value: UInt64,
                         _ order: UpdateOrder) -> Bool {
        var expected = expected
        // Planted: a waker exchanges the word as it is without a mask.
        if case .wait = role, value == WaitState.woken.rawValue, model.mutated("waker exchanges the bare waiting") {
            expected = WaitState.waiting.rawValue
        }
        var result = atomic.compareExchange(expected: expected, desired: value, successOrdering: order.checked,
                                            failureOrdering: .relaxed)
        // Planted: the mask is in a word of its own, so the exchange of the state succeeds
        // whatever the mask is by then.
        if case .wait = role, value == WaitState.interrupted.rawValue, model.mutated("mask apart from the state") {
            while !result.exchanged && WaitState.state(result.original) == WaitState.waiting.rawValue {
                result = atomic.compareExchange(expected: result.original, desired: value, successOrdering: order.checked,
                                                failureOrdering: .relaxed)
            }
        }
        return compared(role, expected, value, result.exchanged)
    }

    private func compared(_ role: ExecRole, _ expected: UInt64, _ value: UInt64, _ exchanged: Bool) -> Bool {
        guard case .wait(let number) = role else { return exchanged }
        let parts = exec!
        if exchanged && value == WaitState.interrupted.rawValue {
            // Its owner relies on it: the precondition of `SleepLockWord.take` is next.
            if parts.seen.blockedOn[number].value != 0 { abandon("the wait of thread \(number) for a sleep lock is interrupted") }
            parts.posting[model.currentThread()] = nil
        }
        // Planted: the timer and the waker both believe that they have woken the thread.
        let wasWaiting = WaitState.state(expected) == WaitState.waiting.rawValue
        if wasWaiting, model.mutated("both wake") { return true }
        if wasWaiting && exchanged && value == WaitState.woken.rawValue { parts.woken[number, default: 0] += 1 }
        return exchanged
    }

    func loaded(_ role: ExecRole, _ value: UInt64) -> UInt64 {
        let parts = exec!, thread = model.currentThread()
        switch role {
        case .isListed(let number):
            let waits = waitState(parts.order[number])
            // Planted: a thread that timed out, or was interrupted, does not leave the list.
            if waits == WaitState.timedOut.rawValue || waits == WaitState.interrupted.rawValue,
               model.mutated("stays on the list") {
                return 0
            }
            // `append`'s precondition is next.
            if waits == WaitState.waiting.rawValue, value != 0 { abandon("thread \(number) joins a list that it is on") }
        case .isArmed(let number):
            // Planted: a thread that was woken, or interrupted, leaves its timer armed.
            if !parts.inHandler.contains(thread), parts.nodes[number] == TimerRef(of: currentThread()),
               waitState(currentThread()) == WaitState.woken.rawValue
                   || waitState(currentThread()) == WaitState.interrupted.rawValue,
               model.mutated("own timer stays armed") {
                return 0
            }
        case .blockedOn:
            // Planted: the others that wait are not moved to the new owner.
            if parts.handingOver.contains(thread), model.mutated("other waiters not moved") { return 0 }
        case .phase:
            // Planted: `arm` accepts while `stop` is under way.
            if value == 3 /* stopping */, parts.inFire.contains(thread), model.mutated("arm accepted while stopping") {
                return 1 /* firing */
            }
        default: break
        }
        return value
    }

    func storing(_ role: ExecRole, _ value: UInt64) {
        let parts = exec!
        switch role {
        case .phase(let number):
            // `armedAgain`, `stopping` and `idle`, of TimerPhase. Only `arm` stores the first.
            if value == 2 { model.expect(parts.stopping[number].value == 0, "a timer is armed while `stop` is under way") }
            if value == 3 { parts.stopping[number].store(1) }
            if value == 0 { parts.stopping[number].store(0) }
        case .queueWord:
            model.expect(holdsQueue(), "a run queue is changed without its lock")
        case .blockedOn(let number):
            // `handOver` stores it of the one that it chooses, and only there is it stored
            // as 0.
            if parts.seen.blockedOn[number].value != 0 { parts.handingOver.insert(model.currentThread()) }
            if value != 0 { parts.blocks[number, default: 0] += 1 }
        default: break
        }
    }

}

extension CheckedWorld: ExecWorld {
    public subscript(thread: ThreadRef) -> ThreadCore<CheckedWorld> {
        @_unsafeSelfDependentResult borrow { exec!.threads[thread.rawValue]!.pointee }
    }
    public subscript(timer: TimerRef) -> TimerNode<CheckedWorld> {
        @_unsafeSelfDependentResult borrow { timerPlace(timer).pointee }
    }
    public subscript(cpu cpu: Int) -> CpuExec<CheckedWorld> {
        @_unsafeSelfDependentResult borrow { exec!.cpus[cpu].pointee }
    }
    public var lending: Lending<CheckedWorld> { @_unsafeSelfDependentResult borrow { exec!.lending!.pointee } }

    /// A thread's timer is the first of its fields.
    private func timerPlace(_ timer: TimerRef) -> UnsafeMutablePointer<TimerNode<CheckedWorld>> {
        guard let thread = timer.thread else { return exec!.timers[timer.rawValue]! }
        return UnsafeMutableRawPointer(exec!.threads[thread.rawValue]!).assumingMemoryBound(to: TimerNode<CheckedWorld>.self)
    }

    public var cpuCount: Int { exec!.cpus.count }

    public func withLock<C: Context & ~Copyable, R>(
        _ lock: borrowing Lock, _ context: inout C, thenMasked next: (R, inout Masked) -> Void,
        _ body: (inout Spinning) -> R) -> R {
        // Interrupts stay masked across the release, so the masking is a part of the lock.
        let wereOn = take(lock)
        let result = hold(lock, body)
        masked { next(result, &$0) }
        model.restoreInterrupts(wereOn)
        return result
    }

    public func currentThread() -> ThreadRef { Self.ref(model.currentThread()) }

    public func switchTo(_ next: ThreadRef, _ context: inout Masked) -> ThreadRef {
        let current = currentThread()
        // Planted: the thread may move while this CPU is still on its stack.
        if model.mutated("on cpu cleared before the switch") {
            self[current].onCpu.store(CpuField.none, .sequentiallyConsistent)
        }
        exec!.onSave(current)
        return Self.ref(model.switchTo(Self.number(next)))
    }

    public func now() -> UInt64 { exec!.clock!.load() }
    /// A timer that is set fires at any moment from then on: an interrupt to this CPU, which
    /// must have a handler, is pending, and the search chooses when it is taken.
    public func setTimer(at: UInt64?) {
        let cpu = model.currentCPU()
        let wasOff = exec!.deadlines[cpu].load() == .max
        exec!.deadlines[cpu].store(at ?? .max)
        // One that was set has its interrupt pending, or the handler that took it sends
        // another before it returns.
        if at != nil, wasOff { model.sendInterrupt(toCPU: cpu) }
    }

    public func idleWait(_ context: inout Masked) {
        exec!.waits[model.currentCPU(), default: 0] += 1
        // Planted: turning interrupts on and waiting are two steps.
        if model.mutated("interrupts on before the wait") {
            model.enableInterrupts()
            model.waitForInterrupt()
        } else {
            model.idleWait()
        }
        model.disableInterrupts()
    }

    public func random() -> UInt64? {
        let numbers = exec!.random
        return numbers.isEmpty ? nil : numbers[model.choose(numbers.count)]
    }

    public func exited(_ thread: ThreadRef, _ context: inout Masked) { exec!.onExit(thread) }

    public func hasProgram() -> Bool { look != nil }
    public func lookAtAttention(_ context: inout Sleepable) -> Look {
        model.expect(exec!.held[model.currentThread()]?.isEmpty ?? true, "a look with a spin lock held")
        return look!()
    }
    /// The models' waits for signals hold none.
    public func holdsSleepLocks() -> Bool { false }

    public func fire(_ timer: TimerRef, _ context: inout InInterrupt) {
        let thread = model.currentThread(), number = exec!.nodes.firstIndex(of: timer)!
        model.expect(exec!.stopping[number].load() == 0, "fire begins after stop has marked the timer")
        exec!.inFire.insert(thread)
        exec!.onFire(timer)
        exec!.inFire.remove(thread)
    }
}
