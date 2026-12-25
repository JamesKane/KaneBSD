// SPDX-License-Identifier: BSD-2-Clause
//
// What a model's code uses. The names are those of Swift's Synchronization, so
// that a world protocol of lib code maps onto them one to one.
//
// Everything that threads share must be a location made by the model: a Swift
// variable shared between threads is invisible to the checker. A thread may keep
// its own variables, and may write one that only the final check reads. They are
// on its stack, so they go with it from CPU to CPU, and no missing order is found
// in them: what must be seen to arrive is a `Plain` or an `Atomic`.
//
// Threads and CPUs: `thread` makes a thread on a CPU of its own. `stoppedThread`
// and `makeCPU` make them apart, and `switchTo` moves them. Thread numbers and
// CPU numbers each count from 0, and are the same while only `thread` is used.
// What says `on thread` or `to thread` means the CPU made with that thread, or
// started with it.

public enum LoadOrdering: Sendable {
    case relaxed, acquiring, sequentiallyConsistent
}

public enum StoreOrdering: Sendable {
    case relaxed, releasing, sequentiallyConsistent
}

public enum UpdateOrdering: Sendable {
    case relaxed, acquiring, releasing, acquiringAndReleasing, sequentiallyConsistent
}

/// A fence has no relaxed form.
public enum FenceOrdering: Sendable {
    case acquiring, releasing, acquiringAndReleasing, sequentiallyConsistent
}

extension LoadOrdering {
    var strength: Strength {
        switch self {
        case .relaxed: Strength()
        case .acquiring: Strength(acquire: true)
        case .sequentiallyConsistent: Strength(acquire: true, sequential: true)
        }
    }
}

extension StoreOrdering {
    var strength: Strength {
        switch self {
        case .relaxed: Strength()
        case .releasing: Strength(release: true)
        case .sequentiallyConsistent: Strength(release: true, sequential: true)
        }
    }
}

extension UpdateOrdering {
    var strength: Strength {
        switch self {
        case .relaxed: Strength()
        case .acquiring: Strength(acquire: true)
        case .releasing: Strength(release: true)
        case .acquiringAndReleasing: Strength(acquire: true, release: true)
        case .sequentiallyConsistent: Strength(acquire: true, release: true, sequential: true)
        }
    }
}

extension FenceOrdering {
    var strength: Strength {
        switch self {
        case .acquiring: Strength(acquire: true)
        case .releasing: Strength(release: true)
        case .acquiringAndReleasing: Strength(acquire: true, release: true)
        case .sequentiallyConsistent: Strength(acquire: true, release: true, sequential: true)
        }
    }
}

/// A way to weaken what one thread, and its interrupt handler, ask for.
public enum Weakening: Hashable, Sendable {
    /// Acquiring loads, updates and fences no longer acquire.
    case acquire
    /// Releasing stores, updates, fences and interrupt sends no longer release.
    case release
    /// Nothing is sequentially consistent; acquiring and releasing stay.
    case sequential
    /// Fences do nothing.
    case fences
}

/// A planted bug: a checker that does not find it proves nothing.
public struct Plant: Sendable {
    /// Switches that the model reads with `mutated`.
    public var mutations: Set<String>
    /// By thread number.
    public var weakened: [Int: Set<Weakening>]

    public init(_ mutations: Set<String> = [], weakened: [Int: Set<Weakening>] = [:]) {
        self.mutations = mutations
        self.weakened = weakened
    }
}

public protocol Word: FixedWidthInteger, UnsignedInteger, Sendable {}
extension UInt8: Word {}
extension UInt32: Word {}
extension UInt64: Word {}

/// An atomic location. One size for its whole life: the model has no mixed sizes.
public struct Atomic<Value: Word> {
    unowned let model: Model
    let cell: Int

    public func load(ordering: LoadOrdering) -> Value {
        Value(truncatingIfNeeded: model.submit(.load(cell, ordering.strength)))
    }

    public func store(_ value: Value, ordering: StoreOrdering) {
        _ = model.submit(.store(cell, UInt64(value), ordering.strength))
    }

    /// Blocks until a value that `condition` accepts can be read, and reads it.
    /// For every loop that only waits: a loop of loads never ends here, because
    /// it may read the old value for ever. `condition` must depend on its
    /// argument and on nothing that changes.
    @discardableResult
    public func wait(ordering: LoadOrdering, until condition: @escaping (Value) -> Bool) -> Value {
        let accepts = { (raw: UInt64) in condition(Value(truncatingIfNeeded: raw)) }
        return Value(truncatingIfNeeded: model.submit(.wait(cell, accepts, ordering.strength)))
    }

    /// An update that always writes. Returns what it read.
    private func update(_ ordering: UpdateOrdering, _ name: String, _ change: @escaping (Value) -> Value) -> Value {
        let raw = { (old: UInt64) -> UInt64? in UInt64(change(Value(truncatingIfNeeded: old))) }
        let strength = ordering.strength
        return Value(truncatingIfNeeded: model.submit(.update(cell, name, raw, strength, strength, weak: false)))
    }

    @discardableResult
    public func exchange(_ desired: Value, ordering: UpdateOrdering) -> Value {
        update(ordering, "exchange \(desired)") { _ in desired }
    }

    @discardableResult
    public func wrappingAdd(_ operand: Value, ordering: UpdateOrdering) -> (oldValue: Value, newValue: Value) {
        let old = update(ordering, "add \(operand)") { $0 &+ operand }
        return (old, old &+ operand)
    }

    @discardableResult
    public func wrappingSubtract(_ operand: Value, ordering: UpdateOrdering) -> (oldValue: Value, newValue: Value) {
        let old = update(ordering, "subtract \(operand)") { $0 &- operand }
        return (old, old &- operand)
    }

    @discardableResult
    public func bitwiseOr(_ operand: Value, ordering: UpdateOrdering) -> (oldValue: Value, newValue: Value) {
        let old = update(ordering, "or \(operand)") { $0 | operand }
        return (old, old | operand)
    }

    @discardableResult
    public func bitwiseAnd(_ operand: Value, ordering: UpdateOrdering) -> (oldValue: Value, newValue: Value) {
        let old = update(ordering, "and \(operand)") { $0 & operand }
        return (old, old & operand)
    }

    private func compare(_ expected: Value, _ desired: Value, _ success: UpdateOrdering, _ failure: LoadOrdering,
                         weak: Bool) -> (exchanged: Bool, original: Value) {
        let change = { (old: UInt64) -> UInt64? in old == UInt64(expected) ? UInt64(desired) : nil }
        let result = model.submit(.update(cell, "compare \(expected) exchange \(desired)", change,
                                          success.strength, failure.strength, weak: weak))
        return (model.exchanged, Value(truncatingIfNeeded: result))
    }

    /// Strong: fails only when what it read is not `expected`. It may read an old value.
    @discardableResult
    public func compareExchange(expected: Value, desired: Value, successOrdering: UpdateOrdering,
                                failureOrdering: LoadOrdering) -> (exchanged: Bool, original: Value) {
        compare(expected, desired, successOrdering, failureOrdering, weak: false)
    }

    @discardableResult
    public func compareExchange(expected: Value, desired: Value, ordering: UpdateOrdering) -> (exchanged: Bool, original: Value) {
        compare(expected, desired, ordering, ordering.onFailure, weak: false)
    }

    /// Weak: may also fail for no reason, once in an execution for each thread,
    /// so that a retry loop ends.
    @discardableResult
    public func weakCompareExchange(expected: Value, desired: Value, successOrdering: UpdateOrdering,
                                    failureOrdering: LoadOrdering) -> (exchanged: Bool, original: Value) {
        compare(expected, desired, successOrdering, failureOrdering, weak: true)
    }

    /// The last value in coherence order. For the final check only.
    public var value: Value { Value(truncatingIfNeeded: model.latest(cell)) }
}

extension UpdateOrdering {
    /// The load of a compare-exchange that fails, when one ordering is given.
    var onFailure: LoadOrdering {
        switch self {
        case .relaxed, .releasing: .relaxed
        case .acquiring, .acquiringAndReleasing: .acquiring
        case .sequentiallyConsistent: .sequentiallyConsistent
        }
    }
}

/// An ordinary variable.
public struct Plain<Value: Word> {
    unowned let model: Model
    let cell: Int

    public func load() -> Value { Value(truncatingIfNeeded: model.access(cell, nil)) }
    public func store(_ value: Value) { _ = model.access(cell, UInt64(value)) }

    /// For the final check only.
    public var value: Value { Value(truncatingIfNeeded: model.plains[cell].value) }
}

/// A spin lock that blocks instead of spinning. It acquires and releases, and
/// no weakening changes that: a model of a lock writes its own from atomics.
public struct Lock {
    unowned let model: Model
    let index: Int

    public func lock() { _ = model.submit(.lock(index)) }
    public func unlock() { model.release(index) }

    /// Turns interrupts off and takes the lock, as one step, and returns whether they were on:
    /// for `restoreInterrupts`. An interrupt may come while it waits for the lock, as if it had
    /// come before they were turned off. So a model that looks for a deadlock between a lock
    /// and a masked CPU uses `disableInterrupts` and `lock`.
    public func lockMasking() -> Bool {
        if model.masked {
            model.observe(0)
            lock()
            return false
        }
        _ = model.submit(.lockMasking(index))
        return true
    }

    public func withLock<R>(_ body: () -> R) -> R {
        lock()
        defer { unlock() }
        return body()
    }
}

extension Model {
    // MARK: Making a model, in the setup closure

    public func atomic<Value: Word>(_ name: String, _ initial: Value = 0) -> Atomic<Value> {
        precondition(!started, "locations are made in the setup closure")
        atomicNames.append(name)
        cells.append([Message(value: UInt64(initial), view: View(seen: [], clock: []))])
        return Atomic(model: self, cell: cells.count - 1)
    }

    public func plain<Value: Word>(_ name: String, _ initial: Value = 0) -> Plain<Value> {
        precondition(!started, "locations are made in the setup closure")
        plains.append(PlainCell(name: name, value: UInt64(initial)))
        return Plain(model: self, cell: plains.count - 1)
    }

    public func lock(_ name: String) -> Lock {
        precondition(!started, "locks are made in the setup closure")
        locks.append(LockState(name: name))
        return Lock(model: self, index: locks.count - 1)
    }

    /// A thread on a CPU of its own. Its number counts from 0 in the order made.
    @discardableResult
    public func thread(_ name: String = "", _ body: @escaping () -> Void) -> Int {
        precondition(!started, "threads are made in the setup closure")
        threads.append((name, body, nil))
        cpus.append((threads.count - 1, true))
        return threads.count - 1
    }

    /// A thread that no CPU runs yet. It runs when it is switched to, or as the
    /// first thread of a CPU. Every thread must end, except one with `mayRemain`:
    /// that one may be left stopped, or waiting for an interrupt, if `mayRemain`
    /// returns true when nothing more can happen. So an idle thread says whether
    /// its CPU's work is over. It reads only `value`s.
    public func stoppedThread(_ name: String = "", mayRemain: (() -> Bool)? = nil,
                              _ body: @escaping () -> Void) -> Int {
        precondition(!started, "threads are made in the setup closure")
        threads.append((name, body, mayRemain))
        apart = true
        return threads.count - 1
    }

    /// A CPU, which starts in `first`, a stopped thread. Returns its number.
    @discardableResult
    public func makeCPU(first: Int) -> Int {
        precondition(!started, "CPUs are made in the setup closure")
        precondition(threads.indices.contains(first) && !cpus.contains { $0.first == first }, "no thread, or taken")
        cpus.append((first, false))
        return cpus.count - 1
    }

    /// Gives a CPU an interrupt handler. The interrupt arrives `times` times by
    /// itself, at any step while interrupts are on, and whenever `sendInterrupt`
    /// asks. The handler runs with interrupts off.
    public func interrupt(onCPU cpu: Int, times: Int = 0, _ handler: @escaping () -> Void) {
        precondition(!started && handlers[cpu] == nil, "one handler for each CPU, made in the setup closure")
        handlers[cpu] = (times, handler)
    }

    public func interrupt(on thread: Int, times: Int = 0, _ handler: @escaping () -> Void) {
        interrupt(onCPU: home(thread), times: times, handler)
    }

    /// The preemption check: `hook` runs after every handler has returned, in
    /// the interrupted thread and before its next step, with interrupts off. It
    /// may switch. The thread then goes on where it was, with interrupts on
    /// again, on whichever CPU switched to it. A CPU whose thread has finished
    /// runs no hook.
    public func afterInterrupt(_ hook: @escaping () -> Void) {
        precondition(!started && self.hook == nil, "one hook, made in the setup closure")
        self.hook = hook
    }

    /// Judges a state where every thread has finished: nil if it is right.
    public func atEnd(_ check: @escaping () -> String?) { ending = check }

    /// Runs when the execution is over, however far it came, and no thread will go on.
    ///
    /// Most executions are left halfway, at a state that was seen before. Their threads'
    /// stacks are then freed as they are, and what those stacks had retained is never
    /// released: no `deinit` runs. So whatever `setup` makes that is not small must be
    /// emptied here, or a search of a few minutes takes all the memory of the computer.
    public func atDrop(_ body: @escaping () -> Void) {
        precondition(!started, "made in the setup closure")
        drops.append(body)
    }

    // MARK: In a thread or a handler

    public func fence(_ ordering: FenceOrdering) { _ = submit(.fence(ordering.strength)) }

    /// Blocks until `unpark` has been called for this thread. One call is kept
    /// if it comes first; more than one are not counted. `unpark` releases and
    /// `park` acquires, as a scheduler's locks do. No spurious returns.
    public func park() { _ = submit(.park) }
    public func unpark(_ thread: Int) { _ = submit(.unpark(thread)) }

    /// Returns whether interrupts were on, for `restoreInterrupts`. Masking what is masked
    /// already is no step: nothing changes, and nobody can tell when it happened.
    @discardableResult
    public func disableInterrupts() -> Bool {
        if masked {
            observe(0)
            return false
        }
        return submit(.mask(false)) != 0
    }
    public func enableInterrupts() { unmask() }
    public func restoreInterrupts(_ wereOn: Bool) { if wereOn { enableInterrupts() } else { disableInterrupts() } }

    public func withInterruptsOff<R>(_ body: () -> R) -> R {
        let wereOn = disableInterrupts()
        defer { restoreInterrupts(wereOn) }
        return body()
    }

    /// An inter-processor interrupt. Sends to a CPU that has one pending merge,
    /// as they do in hardware. Releasing, the handler sees what came before.
    public func sendInterrupt(toCPU cpu: Int, ordering: StoreOrdering = .releasing) {
        _ = submit(.send(cpu, ordering.strength))
    }

    public func sendInterrupt(to thread: Int, ordering: StoreOrdering = .releasing) {
        sendInterrupt(toCPU: home(thread), ordering: ordering)
    }

    // MARK: Switching

    /// This thread stops here, and `next` goes on, on this CPU and with what
    /// this CPU has seen. Returns, when this thread goes on again, the thread
    /// that was left for it. A thread that runs on a CPU, or has ended, cannot
    /// be switched to. On a CPU with a handler, interrupts must be off. A new
    /// thread starts with them as they are, and one that goes on has them as it
    /// left them.
    ///
    /// It orders nothing between CPUs. It saves this thread's registers and
    /// reads the other's, so it is a data race if nothing orders it after the
    /// switch away from `next`.
    @discardableResult
    public func switchTo(_ next: Int) -> Int { Int(submit(.switchTo(next, ends: false))) }

    /// Switches away for good: this thread has ended.
    public func exit(to next: Int) -> Never {
        _ = submit(.switchTo(next, ends: true))
        preconditionFailure("an ended thread went on")
    }

    /// The number of the CPU that runs this now. It may be another after the
    /// next step, if the thread can be preempted.
    public func currentCPU() -> Int { query { _ in cpu(running) } }

    public func currentThread() -> Int { query { $0.current } }

    /// The thread last switched away from on this CPU. A thread that runs for
    /// the first time finds here whom it has to finish.
    public func switchedFrom() -> Int? {
        let left = query { $0.left }
        return left < 0 ? nil : left
    }

    // MARK: Waiting for an interrupt

    /// Turns interrupts on and waits for one, as one step. One that is pending
    /// already ends it. Its handler, and the hook, run before this returns.
    public func idleWait() { _ = submit(.halt(enable: true)) }

    /// Waits for an interrupt that is taken from now on: the second half of
    /// `enableInterrupts()` and a wait in two steps, to plant that bug.
    public func waitForInterrupt() { _ = submit(.halt(enable: false)) }

    /// Whether this run plants the bug `name`.
    public func mutated(_ name: String) -> Bool {
        consulted.insert(name)
        return plant.mutations.contains(name)
    }

    /// The model's own assertion.
    public func expect(_ condition: Bool, _ why: @autoclosure () -> String) {
        if !condition { fail(.assertion, "\(currentName): \(why())") }
    }
}
