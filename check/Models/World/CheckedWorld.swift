// SPDX-License-Identifier: BSD-2-Clause
import Check
import Core
import KernelFoundation
import Synchronization

/// The world that the checker supplies: every word is a location of the model, and every
/// access a step of it. Made in the setup closure, as all that it makes.
public final class CheckedWorld: World {
    public let model: Model
    /// By thread number: how often it is pinned. Its preemption hook must ask.
    private var pins: [Int: Int] = [:]

    public init(_ model: Model) { self.model = model }

    /// Gives a word an address. `borrow` through a protocol, as `ExecWorld`'s subscripts, takes
    /// no type that is made of references alone.
    struct Place: ~Copyable { private let byte = Synchronization.Atomic<UInt8>(0) }

    public struct Word: AtomicWord, ~Copyable {
        let atomic: Check.Atomic<UInt64>
        private let place = Place()
        init(_ atomic: Check.Atomic<UInt64>) { self.atomic = atomic }
        /// For the model's last check only.
        public var value: UInt64 { atomic.value }

        public func load(_ order: LoadOrder) -> UInt64 { atomic.load(ordering: order.checked) }
        public func store(_ value: UInt64, _ order: StoreOrder) { atomic.store(value, ordering: order.checked) }
        public func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { atomic.exchange(value, ordering: order.checked) }
        public func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 { atomic.wrappingAdd(value, ordering: order.checked).oldValue }
        public func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            atomic.wrappingSubtract(value, ordering: order.checked).oldValue
        }
        public func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { atomic.bitwiseOr(bits, ordering: order.checked).oldValue }
        public func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 { atomic.bitwiseAnd(bits, ordering: order.checked).oldValue }
        public func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
            atomic.compareExchange(expected: expected, desired: value, successOrdering: order.checked, failureOrdering: .relaxed)
                .exchanged
        }
    }

    public struct Plain: PlainWord, ~Copyable {
        let plain: Check.Plain<UInt64>
        private let place = Place()
        init(_ plain: Check.Plain<UInt64>) { self.plain = plain }
        public var value: UInt64 { plain.value }
        public func load() -> UInt64 { plain.load() }
        public func store(_ value: UInt64) { plain.store(value) }
    }

    public func makeWord(_ name: StaticString, _ value: UInt64) -> Word { Word(model.atomic("\(name)", value)) }
    public func makePlain(_ name: StaticString, _ value: UInt64) -> Plain { Plain(model.plain("\(name)", value)) }
    public func makeLock(_ name: StaticString, _ rank: LockRank) -> Check.Lock { model.lock("\(name)") }

    public func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Check.Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R {
        let wereOn = model.disableInterrupts()
        lock.lock()
        var spinning = Spinning()
        let result = body(&spinning)
        lock.unlock()
        model.restoreInterrupts(wereOn)
        return result
    }

    public func masked<R>(_ body: (inout Masked) -> R) -> R {
        let wereOn = model.disableInterrupts()
        // For its token. On the build machine it masks nothing.
        let result = withInterruptsMasked { (masked: inout Masked) in body(&masked) }
        model.restoreInterrupts(wereOn)
        return result
    }

    public func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R {
        let thread = model.currentThread()
        pins[thread, default: 0] += 1
        var pinned = Pinned()
        let result = body(&pinned)
        pins[thread]! -= 1
        return result
    }
    public func isPinned(_ thread: Int) -> Bool { pins[thread, default: 0] > 0 }

    public func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int { model.currentCPU() }
    public func cpuHint() -> Int { model.currentCPU() }

    public func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool) {
        // The checker drops it before this returns.
        withoutActuallyEscaping(isDone) { isDone in _ = word.atomic.wait(ordering: .acquiring, until: isDone) }
    }
    public func fence() { model.fence(.sequentiallyConsistent) }
    public func interrupt(_ cpu: Int, _ kind: InterCpu) { model.sendInterrupt(toCPU: cpu) }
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
