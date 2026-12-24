// SPDX-License-Identifier: BSD-3-Clause
// Copyright (c) 2026 James Kane. The conditions are in ../LICENSE.VectraOS.
// From VectraOS lib/check/Checker/Checker.swift, commit d011ec17a298bfc6fabf3e020d68fe56f838c2a8.
//
// One execution of a model: the threads as coroutines, each stopped before its
// next operation, and the state that the operations change. The search over
// executions is Checker.swift. What a load may read is Memory.swift.
import CCheckContext

struct PlainCell {
    var name: String
    var value: UInt64
    /// Who wrote it last, and when by their own clock. -1: nobody has.
    var writer = -1
    var written: UInt32 = 0
    /// For each thread and handler, its last read since that write. 0: none.
    var reads: [UInt32] = []
}

struct LockState {
    var name: String
    var holder = -1
    var view = View(seen: [], clock: [])
}

/// A thread's CPU.
struct Core {
    /// 0 is the thread, 1 its handler.
    var observers: [Observer]
    var interruptsOn = true
    var inHandler = false
    /// Interrupts still to arrive by themselves.
    var spontaneous = 0
    /// Sent and not yet taken, with what the handler acquires from the senders.
    var sent: View?
    /// An unpark not yet taken.
    var permit: View?
    /// What handlers did before they returned.
    var handled: [UInt32]
    var spuriousLeft = true
    var handlerSpuriousLeft = true
}

enum Op {
    case load(Int, Strength)
    case store(Int, UInt64, Strength)
    case update(Int, String, (UInt64) -> UInt64?, Strength, Strength, weak: Bool)
    case wait(Int, (UInt64) -> Bool, Strength)
    case fence(Strength)
    case plain(Int, UInt64?)
    case lock(Int)
    case unlock(Int)
    case park
    case unpark(Int)
    case mask(Bool)
    case send(Int, Strength)
}

/// A thread or a handler as a coroutine.
final class Fiber {
    var body: () -> Void = {}
    var context: OpaquePointer?
    var pending: Op?
    var result: UInt64 = 0
    var done = true
    var operations = 0
    var history: UInt64 = 0xcbf2_9ce4_8422_2325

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
    var thread: Int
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
    var locks: [LockState] = []
    var threads: [(name: String, body: () -> Void)] = []
    var handlers: [Int: (times: Int, body: () -> Void)] = [:]
    var ending: (() -> String?)?

    var started = false
    var cores: [Core] = []
    /// The threads, then a handler for each thread.
    var fibers: [Fiber] = []
    /// The view of the seq_cst fences and stores.
    var sequential: [UInt32] = []
    var failure: (kind: Failure, why: String)?
    /// The thread or handler whose code is running, as an index of `fibers`.
    var running = -1
    var exchanged = false
    var tracing = false
    var trace: [String] = []

    init(_ plant: Plant) { self.plant = plant }

    // MARK: Starting and ending an execution

    func start(tracing: Bool, _ setup: (Model) -> Void) {
        atomicNames = []; cells = []; plains = []; locks = []; threads = []; handlers = [:]; ending = nil
        started = false; failure = nil; running = -1; trace = []
        self.tracing = tracing
        setup(self)
        started = true

        let count = threads.count
        precondition(handlers.keys.allSatisfy { threads.indices.contains($0) }, "a handler for a thread that is not there")
        let empty = View(seen: Array(repeating: 0, count: cells.count), clock: Array(repeating: 0, count: count * 2))
        for i in cells.indices { cells[i][0].view = empty }
        for i in plains.indices { plains[i].reads = Array(repeating: 0, count: count * 2) }
        for i in locks.indices { locks[i].view = empty }
        sequential = empty.seen
        cores = (0..<count).map { t in
            var core = Core(observers: [Observer(empty), Observer(empty)], handled: empty.clock)
            core.observers[0].current.clock[t] = 1
            core.observers[1].current.clock[count + t] = 1
            core.spontaneous = handlers[t]?.times ?? 0
            return core
        }
        while fibers.count < count * 2 { fibers.append(Fiber()) }
        for (i, fiber) in fibers.enumerated() {
            fiber.operations = 0
            fiber.history = 0xcbf2_9ce4_8422_2325
            fiber.done = true
            if i < count { fiber.body = threads[i].body }
        }
        for t in 0..<count { launch(t) }
    }

    func stop() {
        for fiber in fibers { fiber.free() }
        // The closures hold the model, and the model holds them.
        fibers = []
        threads = []
        handlers = [:]
        ending = nil
    }

    private func launch(_ i: Int) {
        let fiber = fibers[i]
        fiber.free()
        fiber.done = false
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

    // MARK: From inside a thread or handler

    /// Waits for the search to choose `op`, and returns what it gave.
    func submit(_ op: Op) -> UInt64 {
        precondition(running >= 0, "only a model's thread or handler may do this")
        let fiber = fibers[running]
        fiber.pending = op
        check_fiber_yield()
        return fiber.result
    }

    /// A plain access. It is a step of its own only where an interrupt could
    /// come before it. Elsewhere its place among other threads' steps does not
    /// matter: they are ordered with it, or it is a race whichever comes first.
    func access(_ cell: Int, _ value: UInt64?) -> UInt64 {
        precondition(running >= 0, "only a model's thread or handler may do this")
        if running < threads.count, handlers[running] != nil, cores[running].interruptsOn {
            return submit(.plain(cell, value))
        }
        let result = performPlain(cell, value)
        fibers[running].observe(result)
        return result
    }

    func latest(_ cell: Int) -> UInt64 { cells[cell][cells[cell].count - 1].value }

    func fail(_ kind: Failure, _ why: String) {
        if failure == nil { failure = (kind, why) }
    }

    var currentName: String { running < 0 ? "model" : name(running) }

    func name(_ i: Int) -> String {
        let t = i % max(threads.count, 1)
        let label = threads[t].name.isEmpty ? "T\(t)" : "T\(t) \(threads[t].name)"
        return i < threads.count ? label : label + " (interrupt)"
    }

    // MARK: What can happen next

    /// The thread or handler that runs on a CPU now.
    private func active(_ t: Int) -> Int { cores[t].inHandler ? threads.count + t : t }

    func actions() -> [Action] {
        var actions: [Action] = []
        for t in threads.indices {
            let i = active(t)
            let fiber = fibers[i]
            if !fiber.done, let op = fiber.pending {
                for variant in variants(op, i) { actions.append(Action(thread: t, variant: variant)) }
            }
            let core = cores[t]
            if handlers[t] != nil, core.interruptsOn, core.spontaneous > 0 || core.sent != nil {
                actions.append(Action(thread: t, interrupt: true))
            }
        }
        return actions
    }

    /// The ways `op` can happen now, the newest value first. None: it blocks.
    private func variants(_ op: Op, _ i: Int) -> [Int] {
        let t = i % threads.count
        let observer = cores[t].observers[i / threads.count]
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
            let spurious = weak && (i < threads.count ? cores[t].spuriousLeft : cores[t].handlerSpuriousLeft)
            for position in (min(strong, failing)..<cells[cell].count).reversed() {
                if change(cells[cell][position].value) == nil {
                    if position >= failing { result.append(position * 2) }
                } else {
                    if position >= strong, free(cell, after: position) { result.append(position * 2) }
                    if spurious, position >= failing { result.append(position * 2 + 1) }
                }
            }
            return result
        case .lock(let lock):
            return locks[lock].holder < 0 ? [0] : []
        case .park:
            return cores[t].permit != nil ? [0] : []
        case .fence, .plain, .unlock, .unpark, .mask, .send:
            return [0]
        }
    }

    // MARK: Doing it

    func apply(_ action: Action) {
        let t = action.thread
        if action.interrupt {
            enterHandler(t)
            return
        }
        let i = active(t)
        let fiber = fibers[i]
        let op = fiber.pending!
        fiber.pending = nil
        fiber.result = perform(op, i, action.variant)
        fiber.operations += 1
        fiber.observe(UInt64(fiber.operations))
        fiber.observe(fiber.result)
        resume(i)
    }

    private func enterHandler(_ t: Int) {
        let i = threads.count + t
        if tracing { trace.append("\(name(i)): taken") }
        // The same CPU, so the same memory views. The handler comes after all
        // the thread has done, but the thread is not after the handler until it
        // turns interrupts off: what both touch with them on is a race.
        move(t, from: 0, to: 1)
        cores[t].observers[1].current.clock.join(cores[t].observers[0].current.clock)
        tick(t)
        if let sent = cores[t].sent {
            cores[t].observers[1].current.join(sent)
            cores[t].sent = nil
        } else {
            cores[t].spontaneous -= 1
        }
        cores[t].inHandler = true
        cores[t].interruptsOn = false
        fibers[i].body = handlers[t]!.body
        launch(i)
    }

    private func leaveHandler(_ t: Int) {
        move(t, from: 1, to: 0)
        cores[t].handled.join(cores[t].observers[1].current.clock)
        tick(threads.count + t)
        cores[t].inHandler = false
        cores[t].interruptsOn = true
    }

    private func move(_ t: Int, from: Int, to: Int) {
        let source = cores[t].observers[from]
        cores[t].observers[to].current.seen = source.current.seen
        cores[t].observers[to].acquirable.seen = source.acquirable.seen
        cores[t].observers[to].released.seen = source.released.seen
        cores[t].observers[to].ordered = source.ordered
    }

    private func tick(_ i: Int) {
        let t = i % threads.count
        cores[t].observers[i / threads.count].current.clock[i] += 1
    }

    /// Later seq_cst loads by `i` stay after this point.
    private func keepOrder(_ i: Int) {
        cores[i % threads.count].observers[i / threads.count].ordered = sequential
    }

    /// What a release by `i` passes on. The CPU's past handlers are part of it.
    private func published(_ i: Int) -> View {
        let t = i % threads.count
        var view = cores[t].observers[i / threads.count].current
        if i < threads.count { view.clock.join(cores[t].handled) }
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
        let t = i % threads.count, level = i / threads.count
        switch op {
        case .load(let cell, let strength), .wait(let cell, _, let strength):
            let strength = ordering(strength, t)
            let value = read(t, level, cell, variant, strength)
            if strength.acquire { keepOrder(i) }
            if tracing {
                let verb = if case .wait = op { "waited for" } else { "load" }
                note(i, "\(verb) \(atomicNames[cell]) -> \(value) \(strength.name)\(stale(cell, variant))")
            }
            return value
        case .store(let cell, let value, let strength):
            let strength = ordering(strength, t)
            insert(cell, after: variant)
            cores[t].observers[level].current.seen[cell] = UInt32(variant + 1)
            var view = strength.release ? published(i) : cores[t].observers[level].released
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
            _ = read(t, level, cell, position, strength)
            exchanged = new != nil
            if variant % 2 == 1 {
                if level == 0 { cores[t].spuriousLeft = false } else { cores[t].handlerSpuriousLeft = false }
            }
            if let new {
                let previous = cells[cell][position].view
                insert(cell, after: position)
                cores[t].observers[level].current.seen[cell] = UInt32(position + 1)
                var view = strength.release ? published(i) : cores[t].observers[level].released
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
            if strength.acquire { cores[t].observers[level].current.join(cores[t].observers[level].acquirable) }
            if strength.sequential {
                // Positions only: two fences order no plain accesses by themselves.
                for c in sequential.indices {
                    sequential[c] = max(sequential[c], cores[t].observers[level].current.seen[c])
                }
                cores[t].observers[level].current.seen = sequential
            }
            if strength.acquire { keepOrder(i) }
            if strength.release {
                cores[t].observers[level].released = published(i)
                tick(i)
            }
            if tracing { note(i, "fence \(strength.name)") }
            return 0
        case .plain(let cell, let value):
            return performPlain(cell, value, by: i)
        case .lock(let lock):
            locks[lock].holder = i
            cores[t].observers[level].current.join(locks[lock].view)
            keepOrder(i)
            if tracing { note(i, "lock \(locks[lock].name)") }
            return 0
        case .unlock(let lock):
            if locks[lock].holder != i { fail(.misuse, "\(name(i)) unlocks \(locks[lock].name), which it does not hold") }
            locks[lock].holder = -1
            locks[lock].view = published(i)
            tick(i)
            if tracing { note(i, "unlock \(locks[lock].name)") }
            return 0
        case .park:
            cores[t].observers[level].current.join(cores[t].permit!)
            cores[t].permit = nil
            keepOrder(i)
            if level != 0 { fail(.misuse, "\(name(i)) parks: a handler may not block") }
            if tracing { note(i, "park returned") }
            return 0
        case .unpark(let other):
            var view = published(i)
            if let already = cores[other].permit { view.join(already) }
            cores[other].permit = view
            tick(i)
            if tracing { note(i, "unpark \(name(other))") }
            return 0
        case .mask(let on):
            if level != 0 {
                if on { fail(.misuse, "\(name(i)) turns interrupts on in a handler") }
                return 0
            }
            let was = cores[t].interruptsOn
            cores[t].interruptsOn = on
            if !on { cores[t].observers[0].current.clock.join(cores[t].handled) }
            if tracing { note(i, "interrupts \(on ? "on" : "off")") }
            return was ? 1 : 0
        case .send(let other, let strength):
            let strength = ordering(strength, t)
            if handlers[other] == nil { fail(.misuse, "\(name(i)) interrupts \(name(other)), which has no handler") }
            var view = View(seen: Array(repeating: 0, count: cells.count), clock: Array(repeating: 0, count: threads.count * 2))
            if strength.release {
                view = published(i)
                tick(i)
            }
            if let already = cores[other].sent { view.join(already) }
            cores[other].sent = view
            if tracing { note(i, "interrupt \(name(other)) \(strength.name)") }
            return 0
        }
    }

    private func read(_ t: Int, _ level: Int, _ cell: Int, _ position: Int, _ strength: Strength) -> UInt64 {
        let message = cells[cell][position]
        var observer = cores[t].observers[level]
        observer.current.seen[cell] = max(observer.current.seen[cell], UInt32(position))
        observer.acquirable.join(message.view)
        if strength.acquire { observer.current.join(message.view) }
        cores[t].observers[level] = observer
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
        for t in cores.indices {
            for o in 0..<2 {
                shift(&cores[t].observers[o].current)
                shift(&cores[t].observers[o].acquirable)
                shift(&cores[t].observers[o].released)
                if cores[t].observers[o].ordered[cell] >= new { cores[t].observers[o].ordered[cell] += 1 }
            }
            if cores[t].permit != nil { shift(&cores[t].permit!) }
            if cores[t].sent != nil { shift(&cores[t].sent!) }
        }
        for l in locks.indices { shift(&locks[l].view) }
        if sequential[cell] >= new { sequential[cell] += 1 }
    }

    private func performPlain(_ cell: Int, _ value: UInt64?, by context: Int? = nil) -> UInt64 {
        let i = context ?? running
        let t = i % threads.count
        let clock = cores[t].observers[i / threads.count].current.clock
        var state = plains[cell]
        if tracing {
            note(i, value.map { "store \(state.name) = \($0) plain" } ?? "load \(state.name) -> \(state.value) plain")
        }
        func race(_ other: Int, _ what: String) {
            fail(.race, "data race on \(state.name): \(name(i)) \(value == nil ? "reads" : "writes") it, "
                 + "and nothing orders that after the \(what) by \(name(other))")
        }
        if state.writer >= 0, state.writer != i, state.written > clock[state.writer] { race(state.writer, "write") }
        if let value {
            for other in state.reads.indices where other != i && state.reads[other] > clock[other] { race(other, "read") }
            state.value = value
            state.writer = i
            state.written = clock[i]
            for other in state.reads.indices { state.reads[other] = 0 }
        } else {
            state.reads[i] = clock[i]
        }
        plains[cell] = state
        return state.value
    }

    // MARK: The end

    /// Called when nothing can happen: a deadlock, or the model's final check.
    func finish() {
        var blocked: [String] = []
        for t in threads.indices {
            let i = active(t)
            guard !fibers[i].done, let op = fibers[i].pending else { continue }
            switch op {
            case .lock(let lock): blocked.append("\(name(i)) wants \(locks[lock].name), held by \(name(locks[lock].holder))")
            case .park: blocked.append("\(name(i)) is parked")
            case .wait(let cell, _, _): blocked.append("\(name(i)) waits on \(atomicNames[cell]), now \(latest(cell))")
            default: blocked.append("\(name(i)) cannot go on")
            }
        }
        if !blocked.isEmpty {
            fail(.deadlock, "deadlock: " + blocked.joined(separator: "; "))
        } else if let why = ending?() {
            fail(.assertion, why)
        }
    }

    // MARK: States

    /// Everything that the rest of the execution depends on. A thread's own
    /// variables are a function of what it has read, which its history hashes.
    func fingerprint() -> Fingerprint {
        var a = Hasher(), b = Hasher()
        b.combine(0x5eed)
        func add<T: Hashable>(_ value: T) {
            a.combine(value)
            b.combine(value)
        }
        add(cells)
        add(sequential)
        for plain in plains { add(plain.value); add(plain.writer); add(plain.written); add(plain.reads) }
        for lock in locks { add(lock.holder); add(lock.view) }
        for core in cores {
            add(core.observers); add(core.interruptsOn); add(core.inHandler); add(core.spontaneous)
            add(core.sent); add(core.permit); add(core.handled)
            add(core.spuriousLeft); add(core.handlerSpuriousLeft)
        }
        for fiber in fibers.prefix(threads.count * 2) { add(fiber.done); add(fiber.operations); add(fiber.history) }
        return Fingerprint(a: a.finalize(), b: b.finalize())
    }

    // MARK: The trace

    private func note(_ i: Int, _ what: String) { trace.append("\(name(i)): \(what)") }

    private func stale(_ cell: Int, _ position: Int) -> String {
        position == cells[cell].count - 1 ? "" : " (old: the newest is \(latest(cell)))"
    }

    private func early(_ cell: Int, _ position: Int) -> String {
        position == cells[cell].count - 1 ? "" : " (ordered before \(cells[cell][position + 1].value))"
    }
}
