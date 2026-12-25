// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Check
import Core
import KernelFoundation
import Synchronization

/// The world that the checker supplies: every word is a location of the model, and every
/// access a step of it. Made in the setup closure, as all that it makes.
///
/// What the models of `kernel-memory` and `threads` need beside this is in CheckedMemory.swift
/// and CheckedExec.swift. A planted bug is a place where the world misbehaves, under
/// `model.mutated`.
public final class CheckedWorld: World {
    public let model: Model
    /// By thread number: how often it is pinned. Its preemption hook must ask.
    private var pins: [Int: Int] = [:]
    /// Set before the shoot-down is made: CheckedMemory.swift.
    var tlbs: Tlbs?
    /// Set before the zone is made: CheckedMemory.swift.
    var magazines: Magazines?
    /// Set by `makeExec`: CheckedExec.swift.
    var exec: ExecParts?
    /// Set before the code under test is made.
    public var remoteInvalidation = RemoteInvalidation.interrupts
    /// Initial values of words and plain variables that are not those that the code under
    /// test asks for, by name and by how many of that name were made before: "full#0". So a
    /// model can begin in the middle.
    public var presets: [String: UInt64] = [:]
    private var made: [String: Int] = [:]

    // What the planted bugs keep. All of it follows from what a thread has done, so it is
    // part of the state without being a location.
    var held: [Int: [() -> Void]] = [:]
    var joining: Set<Int> = []
    var skipsFlush: Set<Int> = []
    var defersNext: Set<Int> = []
    var deferred: [Int: PageRange?] = [:]
    var staleCpu: [Int: Int] = [:]

    public init(_ model: Model) {
        self.model = model
        model.atDrop { [self] in drop() }
    }

    /// Lets go of all that this holds, since its `deinit` may never run: see `Model.atDrop`.
    private func drop() {
        exec?.drop()
        magazines?.drop()
        (exec, magazines, tlbs) = (nil, nil, nil)
        (pins, presets, made, staleCpu) = ([:], [:], [:], [:])
        (held, deferred) = ([:], [:])
        (joining, skipsFlush, defersNext) = ([], [], [])
    }

    /// Gives a word an address. `borrow` through a protocol, as `ExecWorld`'s subscripts, takes
    /// no type that is made of references alone.
    struct Place: ~Copyable { private let byte = Synchronization.Atomic<UInt8>(0) }

    /// What the world does more for some words.
    enum Role: Equatable {
        case ordinary
        /// A word of `pending` of that CPU.
        case pending(Int)
        case cpusOn
        case remaining
        case request
        case loaded
        case magazineList
    }

    public struct Word: AtomicWord, ~Copyable {
        unowned let world: CheckedWorld
        /// Nil: nothing ever changes it from 0, so reading it is no step.
        let atomic: Check.Atomic<UInt64>?
        let role: Role
        private let place = Place()
        init(_ world: CheckedWorld, _ atomic: Check.Atomic<UInt64>?, _ role: Role) {
            self.world = world
            self.atomic = atomic
            self.role = role
        }
        /// For the model's last check only.
        public var value: UInt64 { atomic?.value ?? 0 }

        public func load(_ order: LoadOrder) -> UInt64 { atomic?.load(ordering: order.checked) ?? 0 }
        public func store(_ value: UInt64, _ order: StoreOrder) {
            guard let atomic else { return precondition(value == 0, "a constant word is stored to") }
            if role == .remaining, world.model.mutated("the bit set before the request") {
                let ordering = order.checked
                world.hold { atomic.store(value, ordering: ordering) }
                return
            }
            atomic.store(value, ordering: order.checked)
        }
        public func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            guard let atomic else {
                precondition(value == 0, "a constant word is exchanged")
                return 0
            }
            guard case .pending(let cpu) = role else { return atomic.exchange(value, ordering: order.checked) }
            // Planted: the starting CPU does not run the handler.
            if world.joining.contains(cpu), world.model.mutated("no handler at the start") { return 0 }
            let old = atomic.exchange(value, ordering: order.checked)
            world.tlbs?.hears(cpu)
            return old
        }
        public func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            atomic!.wrappingAdd(value, ordering: order.checked).oldValue
        }
        public func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            let old = atomic!.wrappingSubtract(value, ordering: order.checked).oldValue
            if role == .remaining { world.invalidateWhatWasDeferred() }
            return old
        }
        public func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 {
            switch role {
            case .pending(let cpu):
                // Planted: the interrupt before the bit. `interrupt` then does nothing.
                if world.model.mutated("the interrupt before the bit") { world.send(cpu) }
                return atomic!.bitwiseOr(bits, ordering: order.checked).oldValue
            case .cpusOn:
                let cpu = world.model.currentCPU()
                // Planted: the starting CPU flushes first, and not after.
                if world.model.mutated("the flush before the bit") {
                    world.invalidateHere()
                    world.skipsFlush.insert(cpu)
                }
                world.joining.insert(cpu)
                return atomic!.bitwiseOr(bits, ordering: order.checked).oldValue
            default:
                return atomic!.bitwiseOr(bits, ordering: order.checked).oldValue
            }
        }
        public func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 {
            atomic!.bitwiseAnd(bits, ordering: order.checked).oldValue
        }
        public func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
            atomic!.compareExchange(expected: expected, desired: value, successOrdering: order.checked, failureOrdering: .relaxed)
                .exchanged
        }
    }

    public struct Plain: PlainWord, ~Copyable {
        unowned let world: CheckedWorld
        let plain: Check.Plain<UInt64>
        let role: Role
        private let place = Place()
        init(_ world: CheckedWorld, _ plain: Check.Plain<UInt64>, _ role: Role) {
            self.world = world
            self.plain = plain
            self.role = role
        }
        public var value: UInt64 { plain.value }
        public func load() -> UInt64 {
            let value = plain.load()
            switch role {
            case .request: world.loadedRequest()
            case .loaded: return world.magazines?.loaded(value) ?? value
            default: break
            }
            return value
        }
        public func store(_ value: UInt64) {
            switch role {
            case .request:
                // Planted: the request is written after the bits are set.
                if world.model.mutated("the bit set before the request") {
                    let plain = plain
                    world.hold { plain.store(value) }
                    return
                }
            case .loaded: world.magazines?.storedLoaded()
            default: break
            }
            plain.store(value)
            if role == .magazineList { world.magazines?.listed(value) }
        }
    }

    public struct Lock: ~Copyable {
        let lock: Check.Lock
        private let place = Place()
        init(_ lock: Check.Lock) { self.lock = lock }
    }

    private func next(_ name: StaticString) -> (name: String, number: Int) {
        let name = "\(name)"
        let number = made[name, default: 0]
        made[name] = number + 1
        return (name, number)
    }

    public func makeWord(_ name: StaticString, _ value: UInt64) -> Word {
        let (name, number) = next(name)
        var role = Role.ordinary, isConstant = false
        if tlbs != nil {
            // Words for CPUs 64 and up, which no model has, and `alone`, which none sets,
            // are not steps: they would only add states that differ in nothing.
            switch name {
            case "pending": (role, isConstant) = (.pending(number / 4), number % 4 != 0)
            case "cpus on": (role, isConstant) = (.cpusOn, number % 4 != 0)
            case "alone": isConstant = true
            case "remaining": role = .remaining
            default: break
            }
        }
        let initial = presets["\(name)#\(number)"] ?? value
        return Word(self, isConstant ? nil : model.atomic("\(name) \(number)", initial), role)
    }
    public func makePlain(_ name: StaticString, _ value: UInt64) -> Plain {
        let (name, number) = next(name)
        let role: Role = switch name {
        case "request start", "request pages": .request
        case "loaded": .loaded
        case "full", "empty": .magazineList
        default: .ordinary
        }
        return Plain(self, model.plain("\(name) \(number)", presets["\(name)#\(number)"] ?? value), role)
    }
    public func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock { Lock(model.lock("\(name)")) }

    public func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        let wereOn = model.disableInterrupts()
        lock.lock.lock()
        var spinning = Spinning()
        let result = body(&spinning)
        lock.lock.unlock()
        model.restoreInterrupts(wereOn)
        return result
    }

    public func masked<R>(_ body: (inout Masked) -> R) -> R {
        // Planted: the number is read before interrupts are masked.
        let early = model.mutated("the CPU read before masking") ? model.currentCPU() : nil
        // Planted: they are not masked.
        let wereOn = model.mutated("not masked") ? nil : model.disableInterrupts()
        let thread = model.currentThread()
        let before = staleCpu[thread]
        staleCpu[thread] = early
        // For its token. On the build machine it masks nothing.
        let result = withInterruptsMasked { (masked: inout Masked) in body(&masked) }
        staleCpu[thread] = before
        if let wereOn { model.restoreInterrupts(wereOn) }
        return result
    }

    public func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R {
        let thread = model.currentThread()
        // Planted: preemption is allowed all the same.
        let pins = model.mutated("not pinned") ? 0 : 1
        self.pins[thread, default: 0] += pins
        var pinned = Pinned()
        let result = body(&pinned)
        self.pins[thread]! -= pins
        return result
    }
    public func isPinned(_ thread: Int) -> Bool { pins[thread, default: 0] > 0 }

    public func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int {
        staleCpu[model.currentThread()] ?? model.currentCPU()
    }
    public func cpuHint() -> Int { model.currentCPU() }

    public func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool) {
        var wereOn: Bool?
        if word.role == .remaining {
            // What was held back is written now: after the bits and the interrupts.
            release()
            // Planted: no wait, so the memory is reused too soon.
            if model.mutated("reused before the wait") { return }
            // Planted: the wait is with interrupts masked.
            if model.mutated("waits masked") { wereOn = model.disableInterrupts() }
        }
        // The checker drops it before this returns.
        withoutActuallyEscaping(isDone) { isDone in _ = word.atomic!.wait(ordering: .acquiring, until: isDone) }
        if let wereOn { model.restoreInterrupts(wereOn) }
    }
    public func fence() {
        // Planted: the first fence of a shoot-down, which is the pinned one, is left out.
        if isPinned(model.currentThread()), model.mutated("no first fence") { return }
        model.fence(.sequentiallyConsistent)
    }
    public func interrupt(_ cpu: Int, _ kind: InterCpu) {
        if kind == .shootDown, model.mutated("the interrupt before the bit") { return }
        send(cpu)
    }

    /// An interrupt to a CPU that cannot take it yet is lost.
    func send(_ cpu: Int) {
        if tlbs?.isDeaf(cpu) == true { return }
        model.sendInterrupt(toCPU: cpu)
    }
}

extension LoadOrder {
    var checked: LoadOrdering {
        switch self {
        case .relaxed: .relaxed
        case .acquiring: .acquiring
        case .sequentiallyConsistent: .sequentiallyConsistent
        }
    }
}

extension StoreOrder {
    var checked: StoreOrdering {
        switch self {
        case .relaxed: .relaxed
        case .releasing: .releasing
        case .sequentiallyConsistent: .sequentiallyConsistent
        }
    }
}

extension UpdateOrder {
    var checked: UpdateOrdering {
        switch self {
        case .relaxed: .relaxed
        case .acquiring: .acquiring
        case .releasing: .releasing
        case .acquiringAndReleasing: .acquiringAndReleasing
        case .sequentiallyConsistent: .sequentiallyConsistent
        }
    }
}
