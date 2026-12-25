// SPDX-License-Identifier: BSD-3-Clause
// Copyright (c) 2026 James Kane. The conditions are in ../LICENSE.VectraOS.
// From VectraOS lib/check/Checker/Checker.swift, commit d011ec17a298bfc6fabf3e020d68fe56f838c2a8.
//
// One execution of a model: the threads as coroutines, each stopped before its
// next operation, and the state that the operations change. The search over
// executions is Checker.swift. What a load may read is Memory.swift.
//
// A CPU has the views, the clock and the interrupts. A thread has its stack, and
// so its Swift variables, and runs on the CPU that last switched to it. What a
// thread saw on one CPU it has not seen on another, unless those two CPUs
// synchronised: a switch synchronises nothing.
import CCheckContext

struct PlainCell {
    var name: String
    var value: UInt64
    /// Who wrote it last, and when by their own clock. -1: nobody has.
    var writer = -1
    var written: UInt32 = 0
    /// For each observer (see `Model.slot`), its last read since that write. 0: none.
    var reads: [UInt32] = []
    /// Which thread or handler wrote and read, for the message about a race.
    var writtenBy = -1
    var readBy: [Int] = []
}

struct LockState {
    var name: String
    var holder = -1
    var view = View(seen: [], clock: [])
}

/// A CPU.
struct Core {
    /// 0 is its threads, 1 its handler.
    var observers: [Observer]
    var interruptsOn = true
    var inHandler = false
    /// Interrupts still to arrive by themselves.
    var spontaneous = 0
    /// Sent and not yet taken, with what the handler acquires from the senders.
    var sent: View?
    /// What handlers did before they returned.
    var handled: [UInt32]
    var handlerSpuriousLeft = true
    /// The thread whose stack the CPU is on, which may have finished.
    var current: Int
    /// The thread last switched away from here. -1: none.
    var left = -1
}

/// What a thread has apart from any CPU.
struct Strand {
    /// -1: it is switched away, or has not run yet.
    var cpu = -1
    var started = false
    /// Whether it had interrupts on as it was switched away.
    var interruptsOn = true
    /// Which observer saved its registers as it was switched away, and when by
    /// that one's clock: a plain write, which the next switch to it reads. -1: none.
    var savedBy = -1
    var saved: UInt32 = 0
    /// An unpark not yet taken.
    var permit: View?
    var spuriousLeft = true
}

enum Op {
    case load(Int, Strength)
    case store(Int, UInt64, Strength)
    case update(Int, String, (UInt64) -> UInt64?, Strength, Strength, weak: Bool)
    case wait(Int, (UInt64) -> Bool, Strength)
    case fence(Strength)
    case plain(Int, UInt64?)
    case lock(Int)
    /// Turns interrupts off and takes the lock.
    case lockMasking(Int)
    case unlock(Int)
    case park
    case unpark(Int)
    case mask(Bool)
    case send(Int, Strength)
    case switchTo(Int, ends: Bool)
    /// Waits for an interrupt, after turning interrupts on if `enable`.
    case halt(enable: Bool)
    /// Halted, until an interrupt is taken.
    case sleeping
    /// The interrupt has been taken.
    case woken
    /// Nothing but a step: see `Environment.swift`.
    case step(String)
    /// The search takes each number below this one.
    case choose(Int)
}

/// A thread or a handler as a coroutine.
final class Fiber {
    var body: () -> Void = {}
    var context: OpaquePointer?
    var pending: Op?
    var result: UInt64 = 0
    var done = true
    /// The hook is to run before the pending operation.
    var interrupted = false
    var inHook = false
    var operations = 0
    var history: UInt64 = 0xcbf2_9ce4_8422_2325

    /// What of the pending operation its history does not tell.
    var halted: Int {
        switch pending {
        case .sleeping: 1
        case .woken: 2
        default: 0
        }
    }

    func observe(_ value: UInt64) {
        history = (history ^ value) &* 0x100_0000_01b3
        history ^= history >> 29
    }

    func free() {
        if let context { check_fiber_free(context) }
        context = nil
        pending = nil
    }
}

/// One thing that can happen next.
struct Action {
    var cpu: Int
    /// Takes the pending interrupt, instead of the next operation.
    var interrupt = false
    /// Which value is read, or where the store goes.
    var variant = 0
}

struct Fingerprint: Hashable {
    var a: Int
    var b: Int
}

/// The model that the setup closure fills in, and the state of one execution of it.
public final class Model {
    let plant: Plant
    var consulted: Set<String> = []
    var weakeningsUsed: Set<Int> = []

    // What the setup closure makes.
    var atomicNames: [String] = []
    var cells: [[Message]] = []
    var plains: [PlainCell] = []
    var ghosts: [UInt64] = []
    var locks: [LockState] = []
    var threads: [(name: String, body: () -> Void, mayRemain: (() -> Bool)?)] = []
    /// Each with its first thread. `own`: made with that thread, by `thread`.
    var cpus: [(first: Int, own: Bool)] = []
    /// By CPU.
    var handlers: [Int: (times: Int, body: () -> Void)] = [:]
    /// Runs in an interrupted thread after the handler.
    var hook: (() -> Void)?
    /// Threads and CPUs were made apart, so a trace says which CPU.
    var apart = false
    var ending: (() -> String?)?
    var drops: [() -> Void] = []

    var started = false
    var cores: [Core] = []
    var strands: [Strand] = []
    /// The threads, then a handler for each CPU.
    var fibers: [Fiber] = []
    /// The view of the seq_cst fences and stores.
    var sequential: [UInt32] = []
    var failure: (kind: Failure, why: String)?
    var isPruned = false
    /// The thread or handler whose code is running, as an index of `fibers`.
    var running = -1
    var exchanged = false
    var tracing = false
    var trace: [String] = []

    init(_ plant: Plant) { self.plant = plant }

    // MARK: Starting and ending an execution

    func start(tracing: Bool, _ setup: (Model) -> Void) {
        drop()
        atomicNames = []; cells = []; plains = []; ghosts = []; locks = []; threads = []; cpus = []; handlers = [:]
        hook = nil; ending = nil; apart = false
        started = false; failure = nil; isPruned = false; running = -1; trace = []
        self.tracing = tracing
        setup(self)
        started = true

        let count = threads.count, processors = cpus.count
        precondition(handlers.keys.allSatisfy { cpus.indices.contains($0) }, "a handler for a CPU that is not there")
        let empty = View(seen: Array(repeating: 0, count: cells.count), clock: Array(repeating: 0, count: processors * 2))
        for i in cells.indices { cells[i][0].view = empty }
        for i in plains.indices {
            plains[i].reads = Array(repeating: 0, count: processors * 2)
            plains[i].readBy = Array(repeating: -1, count: processors * 2)
        }
        for i in locks.indices { locks[i].view = empty }
        sequential = empty.seen
        strands = Array(repeating: Strand(), count: count)
        cores = cpus.indices.map { c in
            var core = Core(observers: [Observer(empty), Observer(empty)], handled: empty.clock, current: cpus[c].first)
            core.observers[0].current.clock[c] = 1
            core.observers[1].current.clock[processors + c] = 1
            core.spontaneous = handlers[c]?.times ?? 0
            strands[cpus[c].first].cpu = c
            return core
        }
        while fibers.count < count + processors { fibers.append(Fiber()) }
        for (i, fiber) in fibers.enumerated() {
            fiber.operations = 0
            fiber.history = 0xcbf2_9ce4_8422_2325
            fiber.done = i >= count
            fiber.interrupted = false
            fiber.inHook = false
            if i < count { fiber.body = threads[i].body }
        }
        for cpu in cpus { launch(cpu.first) }
    }

    /// The end of an execution, finished or not.
    private func drop() {
        for fiber in fibers { fiber.free() }
        for body in drops { body() }
        drops = []
    }

    func stop() {
        drop()
        // The closures hold the model, and the model holds them.
        fibers = []
        threads = []
        handlers = [:]
        hook = nil
        ending = nil
    }

    private func launch(_ i: Int) {
        let fiber = fibers[i]
        fiber.free()
        fiber.done = false
        if i < threads.count { strands[i].started = true }
        let box = Unmanaged.passUnretained(fiber).toOpaque()
        fiber.context = check_fiber_new(256 << 10, { argument in
            Unmanaged<Fiber>.fromOpaque(argument!).takeUnretainedValue().body()
        }, box)
        resume(i)
    }

    private func resume(_ i: Int) {
        running = i
        let finished = check_fiber_resume(fibers[i].context)
        if finished {
            fibers[i].done = true
            if i >= threads.count { leaveHandler(i - threads.count) }
        }
        running = -1
    }

    // MARK: Which is which

    private func level(_ i: Int) -> Int { i < threads.count ? 0 : 1 }

    /// The CPU of a thread or handler. A thread that is not on one has -1.
    func cpu(_ i: Int) -> Int { i < threads.count ? strands[i].cpu : i - threads.count }

    /// The observer it is now: the index of its clock.
    private func slot(_ i: Int) -> Int { level(i) * cpus.count + cpu(i) }

    /// The thread whose weakenings apply. A handler has those of its CPU's first.
    private func owner(_ i: Int) -> Int { i < threads.count ? i : cpus[i - threads.count].first }

    private func observer(_ i: Int) -> Observer { cores[cpu(i)].observers[level(i)] }

    /// The thread whose park permit `i` takes.
    private func sleeper(_ i: Int) -> Int { i < threads.count ? i : cores[cpu(i)].current }

    /// The CPU made with a thread, or started with it.
    func home(_ thread: Int) -> Int {
        guard let c = cpus.firstIndex(where: { $0.first == thread }) else {
            preconditionFailure("thread \(thread) is the first of no CPU: name the CPU")
        }
        return c
    }

    // MARK: From inside a thread or handler

    /// Waits for the search to choose `op`, and returns what it gave.
    func submit(_ op: Op) -> UInt64 {
        precondition(running >= 0, "only a model's thread or handler may do this")
        let fiber = fibers[running]
        fiber.pending = op
        while true {
            check_fiber_yield()
            if !fiber.interrupted { return fiber.result }
            fiber.interrupted = false
            preempted(fiber)
        }
    }

    /// The hook, in the thread that was interrupted and before what it was
    /// about to do. It may switch, so this may return on another CPU.
    private func preempted(_ fiber: Fiber) {
        let pending = fiber.pending
        fiber.pending = nil
        fiber.inHook = true
        // Where the thread was interrupted is part of its history.
        fiber.observe(0x686f_6f6b)
        hook!()
        fiber.observe(0x646f_6e65)
        fiber.inHook = false
        fiber.pending = pending
        // As they were before the interrupt, on whichever CPU this is.
        cores[cpu(running)].interruptsOn = true
    }

    // MARK: Operations that are no step of their own
    //
    // With interrupts masked, a release, and turning interrupts on, only let others do more.
    // Whatever another CPU can do before one, it can also do after it, and see no less. So
    // they are done at once, as a part of the step before: no execution is lost, and there are
    // far fewer states.

    func release(_ lock: Int) {
        if masked { _ = perform(.unlock(lock), running, 0) } else { _ = submit(.unlock(lock)) }
    }

    func unmask() {
        precondition(running >= 0, "only a model's thread or handler may do this")
        if running < threads.count, !cores[cpu(running)].interruptsOn, !fibers[running].inHook {
            _ = perform(.mask(true), running, 0)
        } else {
            _ = submit(.mask(true))
        }
    }

    /// A plain access. It is a step of its own only where an interrupt could
    /// come before it. Elsewhere its place among other threads' steps does not
    /// matter: they are ordered with it, or it is a race whichever comes first.
    func access(_ cell: Int, _ value: UInt64?) -> UInt64 {
        precondition(running >= 0, "only a model's thread or handler may do this")
        if running < threads.count, handlers[cpu(running)] != nil, cores[cpu(running)].interruptsOn {
            return submit(.plain(cell, value))
        }
        let result = performPlain(cell, value)
        fibers[running].observe(result)
        return result
    }

    /// Something about where the code is, which it may keep and act on.
    func query(_ answer: (Core) -> Int) -> Int {
        precondition(running >= 0, "only a model's thread or handler may do this")
        let result = answer(cores[cpu(running)])
        fibers[running].observe(0x7175_6572_7900_0000 &+ UInt64(bitPattern: Int64(result)))
        return result
    }

    func latest(_ cell: Int) -> UInt64 { cells[cell][cells[cell].count - 1].value }

    func fail(_ kind: Failure, _ why: String) {
        if failure == nil { failure = (kind, why) }
    }

    /// Whether the running code has interrupts masked. A handler always has.
    var masked: Bool {
        precondition(running >= 0, "only a model's thread or handler may do this")
        return running >= threads.count || !cores[cpu(running)].interruptsOn
    }

    var currentName: String { running < 0 ? "model" : name(running) }

    private func label(_ t: Int) -> String { threads[t].name.isEmpty ? "T\(t)" : "T\(t) \(threads[t].name)" }

    func name(_ i: Int) -> String {
        if i < threads.count { return label(i) }
        let c = i - threads.count
        return (cpus[c].own ? label(cpus[c].first) : "CPU \(c)") + " (interrupt)"
    }

    // MARK: What can happen next

    /// The thread or handler that runs on a CPU now.
    private func active(_ c: Int) -> Int { cores[c].inHandler ? threads.count + c : cores[c].current }

    func actions() -> [Action] {
        var actions: [Action] = []
        for c in cpus.indices {
            let i = active(c)
            let fiber = fibers[i]
            if !fiber.done, let op = fiber.pending {
                for variant in variants(op, i) { actions.append(Action(cpu: c, variant: variant)) }
            }
            let core = cores[c]
            if handlers[c] != nil, core.interruptsOn, core.spontaneous > 0 || core.sent != nil {
                actions.append(Action(cpu: c, interrupt: true))
            }
        }
        return actions
    }

    /// The ways `op` can happen now, the newest value first. None: it blocks.
    private func variants(_ op: Op, _ i: Int) -> [Int] {
        let t = owner(i)
        let observer = observer(i)
        func oldest(_ cell: Int, _ strength: Strength, _ global: [UInt32]) -> Int {
            let seen = observer.current.seen[cell]
            return Int(weaken(strength, t).sequential ? max(seen, global[cell]) : seen)
        }
        func free(_ cell: Int, after position: Int) -> Bool {
            position + 1 == cells[cell].count || !cells[cell][position + 1].glued
        }
        switch op {
        case .load(let cell, let strength):
            return (oldest(cell, strength, observer.ordered)..<cells[cell].count).reversed()
        case .wait(let cell, let accepts, let strength):
            return (oldest(cell, strength, observer.ordered)..<cells[cell].count).reversed().filter { accepts(cells[cell][$0].value) }
        case .store(let cell, _, let strength):
            return (oldest(cell, strength, sequential)..<cells[cell].count).reversed().filter { free(cell, after: $0) }
        case .update(let cell, _, let change, let success, let failure, let weak):
            // Twice the position, and one more for a weak one that fails for no reason.
            var result: [Int] = []
            let strong = oldest(cell, success, observer.ordered), failing = oldest(cell, failure, observer.ordered)
            let spurious = weak && (i < threads.count ? strands[i].spuriousLeft : cores[cpu(i)].handlerSpuriousLeft)
            for position in (min(strong, failing)..<cells[cell].count).reversed() {
                if change(cells[cell][position].value) == nil {
                    if position >= failing { result.append(position * 2) }
                } else {
                    if position >= strong, free(cell, after: position) { result.append(position * 2) }
                    if spurious, position >= failing { result.append(position * 2 + 1) }
                }
            }
            return result
        case .lock(let lock), .lockMasking(let lock):
            return locks[lock].holder < 0 ? [0] : []
        case .park:
            return strands[sleeper(i)].permit != nil ? [0] : []
        case .sleeping:
            return []
        case .choose(let count):
            return Array(0..<count)
        case .fence, .plain, .unlock, .unpark, .mask, .send, .switchTo, .halt, .woken, .step:
            return [0]
        }
    }

    // MARK: Doing it

    func apply(_ action: Action) {
        let c = action.cpu
        if action.interrupt {
            enterHandler(c)
            return
        }
        let i = active(c)
        let fiber = fibers[i]
        switch fiber.pending! {
        case .switchTo(let next, let ends):
            fiber.pending = nil
            switchThreads(i, to: next, ends: ends)
        case .halt(let enable):
            fiber.pending = nil
            halt(i, enable: enable)
            step(fiber, 0)
        default:
            performPending(fiber, i, action.variant)
            resume(i)
        }
    }

    /// Apart from `apply`, so that nothing holds the operation when its thread goes on: its
    /// closure may be one that must not outlive the call it was passed to.
    @inline(never) private func performPending(_ fiber: Fiber, _ i: Int, _ variant: Int) {
        let op = fiber.pending!
        fiber.pending = nil
        step(fiber, perform(op, i, variant))
    }

    private func step(_ fiber: Fiber, _ result: UInt64) {
        fiber.result = result
        fiber.operations += 1
        fiber.observe(UInt64(fiber.operations))
        fiber.observe(result)
    }

    /// The running thread stops where it is, and `next` goes on in its place,
    /// with the views of this CPU as they are.
    private func switchThreads(_ i: Int, to next: Int, ends: Bool) {
        precondition(threads.indices.contains(next), "a switch to a thread that is not there")
        if i >= threads.count { return fail(.misuse, "\(name(i)) switches: a handler may not") }
        let c = cpu(i)
        if handlers[c] != nil, cores[c].interruptsOn {
            return fail(.misuse, "\(name(i)) switches with interrupts on")
        }
        if tracing { note(i, ends ? "ends, and switches to \(label(next))" : "switches to \(label(next))") }
        if next == i { return fail(.badSwitch, "\(name(i)) switches to itself, which is running") }
        if fibers[next].done { return fail(.badSwitch, "\(name(i)) switches to \(label(next)), which has ended") }
        if strands[next].cpu >= 0 {
            return fail(.badSwitch, "\(name(i)) switches to \(label(next)), which still runs on CPU \(strands[next].cpu)")
        }
        let clock = cores[c].observers[0].current.clock
        if strands[next].savedBy >= 0, strands[next].saved > clock[strands[next].savedBy] {
            return fail(.race, "\(name(i)) switches to \(label(next)), and nothing orders that after the switch away "
                        + "from it on CPU \(strands[next].savedBy)")
        }
        strands[i].savedBy = c
        strands[i].saved = clock[c]
        strands[i].cpu = -1
        strands[i].interruptsOn = cores[c].interruptsOn
        fibers[i].done = ends
        strands[next].cpu = c
        cores[c].current = next
        cores[c].left = i
        if !strands[next].started {
            launch(next)
        } else {
            // Its own again, as its code would restore them. A CPU with a
            // handler was masked, and so was a thread that switched there.
            cores[c].interruptsOn = strands[next].interruptsOn
            step(fibers[next], UInt64(i))
            resume(next)
        }
    }

    private func halt(_ i: Int, enable: Bool) {
        if i >= threads.count { return fail(.misuse, "\(name(i)) waits for an interrupt: a handler may not") }
        if enable {
            if fibers[i].inHook { return fail(.misuse, "\(name(i)) turns interrupts on in the hook") }
            let c = cpu(i)
            cores[c].interruptsOn = true
            cores[c].observers[0].current.clock.join(cores[c].handled)
        }
        fibers[i].pending = .sleeping
        if tracing { note(i, enable ? "turns interrupts on and waits" : "waits for an interrupt") }
    }

    private func enterHandler(_ c: Int) {
        let i = threads.count + c
        if case .sleeping = fibers[cores[c].current].pending { fibers[cores[c].current].pending = .woken }
        if tracing { note(i, "taken") }
        // The same CPU, so the same memory views. The handler comes after all
        // the thread has done, but the thread is not after the handler until it
        // turns interrupts off: what both touch with them on is a race.
        move(c, from: 0, to: 1)
        cores[c].observers[1].current.clock.join(cores[c].observers[0].current.clock)
        tick(i)
        if let sent = cores[c].sent {
            cores[c].observers[1].current.join(sent)
            cores[c].sent = nil
        } else {
            cores[c].spontaneous -= 1
        }
        cores[c].inHandler = true
        cores[c].interruptsOn = false
        fibers[i].body = handlers[c]!.body
        launch(i)
    }

    private func leaveHandler(_ c: Int) {
        move(c, from: 1, to: 0)
        cores[c].handled.join(cores[c].observers[1].current.clock)
        tick(threads.count + c)
        cores[c].inHandler = false
        cores[c].interruptsOn = true
        let thread = cores[c].current
        if hook != nil, !fibers[thread].done {
            // Masked until the hook has returned.
            cores[c].interruptsOn = false
            cores[c].observers[0].current.clock.join(cores[c].handled)
            fibers[thread].interrupted = true
            resume(thread)
        }
    }

    private func move(_ c: Int, from: Int, to: Int) {
        let source = cores[c].observers[from]
        cores[c].observers[to].current.seen = source.current.seen
        cores[c].observers[to].acquirable.seen = source.acquirable.seen
        cores[c].observers[to].released.seen = source.released.seen
        cores[c].observers[to].ordered = source.ordered
    }

    private func tick(_ i: Int) {
        cores[cpu(i)].observers[level(i)].current.clock[slot(i)] += 1
    }

    /// Later seq_cst loads by `i` stay after this point.
    private func keepOrder(_ i: Int) {
        cores[cpu(i)].observers[level(i)].ordered = sequential
    }

    /// What a release by `i` passes on. The CPU's past handlers are part of it.
    private func published(_ i: Int) -> View {
        var view = observer(i).current
        if i < threads.count { view.clock.join(cores[cpu(i)].handled) }
        return view
    }

    private func weaken(_ strength: Strength, _ t: Int) -> Strength {
        guard let weakened = plant.weakened[t] else { return strength }
        var result = strength
        if weakened.contains(.acquire) { result.acquire = false }
        if weakened.contains(.release) { result.release = false }
        if weakened.contains(.sequential) { result.sequential = false }
        return result
    }

    /// The ordering that thread `t` really gets, noting that a plant did something.
    private func ordering(_ strength: Strength, _ t: Int) -> Strength {
        let result = weaken(strength, t)
        if result.name != strength.name { weakeningsUsed.insert(t) }
        return result
    }

    private func perform(_ op: Op, _ i: Int, _ variant: Int) -> UInt64 {
        let t = owner(i), c = cpu(i), level = level(i)
        switch op {
        case .load(let cell, let strength), .wait(let cell, _, let strength):
            let strength = ordering(strength, t)
            let value = read(c, level, cell, variant, strength)
            if strength.acquire { keepOrder(i) }
            if tracing {
                let verb = if case .wait = op { "waited for" } else { "load" }
                note(i, "\(verb) \(atomicNames[cell]) -> \(value) \(strength.name)\(stale(cell, variant))")
            }
            return value
        case .store(let cell, let value, let strength):
            let strength = ordering(strength, t)
            insert(cell, after: variant)
            cores[c].observers[level].current.seen[cell] = UInt32(variant + 1)
            var view = strength.release ? published(i) : cores[c].observers[level].released
            view.seen[cell] = UInt32(variant + 1)
            cells[cell].insert(Message(value: value, view: view), at: variant + 1)
            if strength.sequential {
                sequential[cell] = UInt32(variant + 1)
                keepOrder(i)
            }
            if strength.release { tick(i) }
            if tracing { note(i, "store \(atomicNames[cell]) = \(value) \(strength.name)\(early(cell, variant + 1))") }
            return 0
        case .update(let cell, let verb, let change, let success, let failure, _):
            let position = variant / 2
            let old = cells[cell][position].value
            let new = variant % 2 == 0 ? change(old) : nil
            let strength = ordering(new == nil ? failure : success, t)
            _ = read(c, level, cell, position, strength)
            exchanged = new != nil
            if variant % 2 == 1 {
                if level == 0 { strands[i].spuriousLeft = false } else { cores[c].handlerSpuriousLeft = false }
            }
            if let new {
                let previous = cells[cell][position].view
                insert(cell, after: position)
                cores[c].observers[level].current.seen[cell] = UInt32(position + 1)
                var view = strength.release ? published(i) : cores[c].observers[level].released
                view.join(previous)
                view.seen[cell] = UInt32(position + 1)
                cells[cell].insert(Message(value: new, view: view, glued: true), at: position + 1)
                if strength.sequential { sequential[cell] = max(sequential[cell], UInt32(position + 1)) }
                if strength.release { tick(i) }
            }
            if strength.acquire || strength.sequential && new != nil { keepOrder(i) }
            if tracing {
                let outcome = new.map { "\(old) -> \($0)" } ?? "failed, read \(old)\(variant % 2 == 1 ? " (for no reason)" : "")"
                note(i, "\(verb) on \(atomicNames[cell]): \(outcome) \(strength.name)\(new == nil ? stale(cell, position) : "")")
            }
            // The thread must see which of the two happened.
            fibers[i].observe(exchanged ? 1 : 0)
            return old
        case .fence(let asked):
            var strength = ordering(asked, t)
            if plant.weakened[t]?.contains(.fences) == true {
                weakeningsUsed.insert(t)
                strength = Strength()
            }
            if strength.acquire { cores[c].observers[level].current.join(cores[c].observers[level].acquirable) }
            if strength.sequential {
                // Positions only: two fences order no plain accesses by themselves.
                for cell in sequential.indices {
                    sequential[cell] = max(sequential[cell], cores[c].observers[level].current.seen[cell])
                }
                cores[c].observers[level].current.seen = sequential
            }
            if strength.acquire { keepOrder(i) }
            if strength.release {
                cores[c].observers[level].released = published(i)
                tick(i)
            }
            if tracing { note(i, "fence \(strength.name)") }
            return 0
        case .plain(let cell, let value):
            return performPlain(cell, value, by: i)
        case .lock(let lock):
            locks[lock].holder = i
            cores[c].observers[level].current.join(locks[lock].view)
            keepOrder(i)
            if tracing { note(i, "lock \(locks[lock].name)") }
            return 0
        case .lockMasking(let lock):
            _ = perform(.mask(false), i, 0)
            return perform(.lock(lock), i, 0)
        case .unlock(let lock):
            if locks[lock].holder != i { fail(.misuse, "\(name(i)) unlocks \(locks[lock].name), which it does not hold") }
            locks[lock].holder = -1
            locks[lock].view = published(i)
            tick(i)
            if tracing { note(i, "unlock \(locks[lock].name)") }
            return 0
        case .park:
            let thread = sleeper(i)
            cores[c].observers[level].current.join(strands[thread].permit!)
            strands[thread].permit = nil
            keepOrder(i)
            if level != 0 { fail(.misuse, "\(name(i)) parks: a handler may not block") }
            if tracing { note(i, "park returned") }
            return 0
        case .unpark(let other):
            var view = published(i)
            if let already = strands[other].permit { view.join(already) }
            strands[other].permit = view
            tick(i)
            if tracing { note(i, "unpark \(name(other))") }
            return 0
        case .mask(let on):
            if level != 0 {
                if on { fail(.misuse, "\(name(i)) turns interrupts on in a handler") }
                return 0
            }
            if on, fibers[i].inHook { fail(.misuse, "\(name(i)) turns interrupts on in the hook") }
            let was = cores[c].interruptsOn
            cores[c].interruptsOn = on
            if !on { cores[c].observers[0].current.clock.join(cores[c].handled) }
            if tracing { note(i, "interrupts \(on ? "on" : "off")") }
            return was ? 1 : 0
        case .send(let other, let strength):
            let strength = ordering(strength, t)
            precondition(cpus.indices.contains(other), "an interrupt to a CPU that is not there")
            if handlers[other] == nil {
                let target = cpus[other].own ? label(cpus[other].first) : "CPU \(other)"
                fail(.misuse, "\(name(i)) interrupts \(target), which has no handler")
            }
            var view = View(seen: Array(repeating: 0, count: cells.count), clock: Array(repeating: 0, count: cpus.count * 2))
            if strength.release {
                view = published(i)
                tick(i)
            }
            if let already = cores[other].sent { view.join(already) }
            cores[other].sent = view
            if tracing {
                note(i, "interrupt \(cpus[other].own ? label(cpus[other].first) : "CPU \(other)") \(strength.name)")
            }
            return 0
        case .step(let what):
            if tracing { note(i, what) }
            return 0
        case .choose(let count):
            if tracing { note(i, "chooses \(variant) of \(count)") }
            return UInt64(variant)
        case .woken:
            if tracing { note(i, "the wait is over") }
            return 0
        case .switchTo, .halt, .sleeping:
            preconditionFailure("not performed here")
        }
    }

    private func read(_ c: Int, _ level: Int, _ cell: Int, _ position: Int, _ strength: Strength) -> UInt64 {
        let message = cells[cell][position]
        var observer = cores[c].observers[level]
        observer.current.seen[cell] = max(observer.current.seen[cell], UInt32(position))
        observer.acquirable.join(message.view)
        if strength.acquire { observer.current.join(message.view) }
        cores[c].observers[level] = observer
        return message.value
    }

    /// Makes room after `position` in a location: every view of what is later moves up.
    private func insert(_ cell: Int, after position: Int) {
        let new = UInt32(position + 1)
        if new == cells[cell].count { return }
        func shift(_ view: inout View) {
            if view.seen[cell] >= new { view.seen[cell] += 1 }
        }
        for c in cells.indices { for m in cells[c].indices { shift(&cells[c][m].view) } }
        for c in cores.indices {
            for o in 0..<2 {
                shift(&cores[c].observers[o].current)
                shift(&cores[c].observers[o].acquirable)
                shift(&cores[c].observers[o].released)
                if cores[c].observers[o].ordered[cell] >= new { cores[c].observers[o].ordered[cell] += 1 }
            }
            if cores[c].sent != nil { shift(&cores[c].sent!) }
        }
        for t in strands.indices where strands[t].permit != nil { shift(&strands[t].permit!) }
        for l in locks.indices { shift(&locks[l].view) }
        if sequential[cell] >= new { sequential[cell] += 1 }
    }

    private func performPlain(_ cell: Int, _ value: UInt64?, by context: Int? = nil) -> UInt64 {
        let i = context ?? running
        let o = slot(i)
        let clock = observer(i).current.clock
        var state = plains[cell]
        if tracing {
            note(i, value.map { "store \(state.name) = \($0) plain" } ?? "load \(state.name) -> \(state.value) plain")
        }
        func race(_ other: Int, _ by: Int, _ what: String) {
            let place = apart ? " on CPU \(other % cpus.count)" : ""
            fail(.race, "data race on \(state.name): \(name(i)) \(value == nil ? "reads" : "writes") it, "
                 + "and nothing orders that after the \(what) by \(name(by))\(place)")
        }
        if state.writer >= 0, state.writer != o, state.written > clock[state.writer] {
            race(state.writer, state.writtenBy, "write")
        }
        if let value {
            for other in state.reads.indices where other != o && state.reads[other] > clock[other] {
                race(other, state.readBy[other], "read")
            }
            state.value = value
            state.writer = o
            state.writtenBy = i
            state.written = clock[o]
            for other in state.reads.indices { state.reads[other] = 0 }
        } else {
            state.reads[o] = clock[o]
            state.readBy[o] = i
        }
        plains[cell] = state
        return state.value
    }

    // MARK: The end

    /// Called when nothing can happen: a deadlock, or the model's final check.
    func finish() {
        var blocked: [String] = []
        for c in cpus.indices {
            let i = active(c)
            guard !fibers[i].done, let op = fibers[i].pending else { continue }
            switch op {
            case .lock(let lock), .lockMasking(let lock): blocked.append("\(name(i)) wants \(locks[lock].name), held by \(name(locks[lock].holder))")
            case .park: blocked.append("\(name(i)) is parked")
            case .wait(let cell, _, _): blocked.append("\(name(i)) waits on \(atomicNames[cell]), now \(latest(cell))")
            case .sleeping:
                if threads[i].mayRemain?() != true { blocked.append("\(name(i)) waits for an interrupt that does not come") }
            default: blocked.append("\(name(i)) cannot go on")
            }
        }
        for t in threads.indices where !fibers[t].done && strands[t].cpu < 0 && threads[t].mayRemain?() != true {
            blocked.append("\(name(t)) \(strands[t].started ? "was switched away and never went on" : "never ran")")
        }
        if !blocked.isEmpty {
            fail(.deadlock, "deadlock: " + blocked.joined(separator: "; "))
        } else if let why = ending?() {
            fail(.assertion, why)
        }
    }

    // MARK: States

    /// Everything that the rest of the execution depends on. A thread's own
    /// variables are a function of what it has read and been told, which its
    /// history hashes.
    func fingerprint() -> Fingerprint {
        var a = Hasher(), b = Hasher()
        b.combine(0x5eed)
        func add<T: Hashable>(_ value: T) {
            a.combine(value)
            b.combine(value)
        }
        add(cells)
        add(sequential)
        add(ghosts)
        // A variable that nobody has used is in every state as it was made, and there may be
        // many: the lists of a run queue.
        for (index, plain) in plains.enumerated() where plain.writer >= 0 || plain.reads.contains(where: { $0 != 0 }) {
            add(index); add(plain.value); add(plain.writer); add(plain.written); add(plain.reads)
        }
        for lock in locks { add(lock.holder); add(lock.view) }
        for core in cores {
            add(core.observers); add(core.interruptsOn); add(core.inHandler); add(core.spontaneous)
            add(core.sent); add(core.handled); add(core.handlerSpuriousLeft)
            add(core.current); add(core.left)
        }
        for strand in strands {
            add(strand.cpu); add(strand.started); add(strand.interruptsOn)
            add(strand.savedBy); add(strand.saved)
            add(strand.permit); add(strand.spuriousLeft)
        }
        for fiber in fibers.prefix(threads.count + cpus.count) {
            add(fiber.done); add(fiber.operations); add(fiber.history); add(fiber.inHook); add(fiber.halted)
        }
        return Fingerprint(a: a.finalize(), b: b.finalize())
    }

    // MARK: The trace

    private func note(_ i: Int, _ what: String) {
        trace.append("\(name(i))\(apart ? " on CPU \(cpu(i))" : ""): \(what)")
    }

    private func stale(_ cell: Int, _ position: Int) -> String {
        position == cells[cell].count - 1 ? "" : " (old: the newest is \(latest(cell)))"
    }

    private func early(_ cell: Int, _ position: Int) -> String {
        position == cells[cell].count - 1 ? "" : " (ordered before \(cells[cell][position + 1].value))"
    }
}
