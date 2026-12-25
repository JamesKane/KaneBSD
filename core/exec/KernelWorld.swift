// SPDX-License-Identifier: BSD-2-Clause
import Arch
import CFoundation
import KernelFoundation
import Synchronization

/// The world that the kernel runs in. It has no size.
public struct KernelWorld: World {
    @inline(__always) public init() {}

    public struct Word: ~Copyable, AtomicWord {
        private let word: Atomic<UInt64>
        @inline(__always) init(_ value: UInt64) { word = Atomic(value) }

        @inline(__always) public func load(_ order: LoadOrder) -> UInt64 {
            switch order {
            case .relaxed: word.load(ordering: .relaxed)
            case .acquiring: word.load(ordering: .acquiring)
            case .sequentiallyConsistent: word.load(ordering: .sequentiallyConsistent)
            }
        }
        @inline(__always) public func store(_ value: UInt64, _ order: StoreOrder) {
            switch order {
            case .relaxed: word.store(value, ordering: .relaxed)
            case .releasing: word.store(value, ordering: .releasing)
            case .sequentiallyConsistent:
                word.store(value, ordering: .sequentiallyConsistent)
                fenceAfterOrderedStore()
            }
        }
        @inline(__always) public func exchange(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            switch order {
            case .relaxed: word.exchange(value, ordering: .relaxed)
            case .acquiring: word.exchange(value, ordering: .acquiring)
            case .releasing: word.exchange(value, ordering: .releasing)
            case .acquiringAndReleasing: word.exchange(value, ordering: .acquiringAndReleasing)
            case .sequentiallyConsistent: word.exchange(value, ordering: .sequentiallyConsistent)
            }
        }
        @inline(__always) public func add(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            switch order {
            case .relaxed: word.wrappingAdd(value, ordering: .relaxed).oldValue
            case .acquiring: word.wrappingAdd(value, ordering: .acquiring).oldValue
            case .releasing: word.wrappingAdd(value, ordering: .releasing).oldValue
            case .acquiringAndReleasing: word.wrappingAdd(value, ordering: .acquiringAndReleasing).oldValue
            case .sequentiallyConsistent: word.wrappingAdd(value, ordering: .sequentiallyConsistent).oldValue
            }
        }
        @inline(__always) public func subtract(_ value: UInt64, _ order: UpdateOrder) -> UInt64 {
            switch order {
            case .relaxed: word.wrappingSubtract(value, ordering: .relaxed).oldValue
            case .acquiring: word.wrappingSubtract(value, ordering: .acquiring).oldValue
            case .releasing: word.wrappingSubtract(value, ordering: .releasing).oldValue
            case .acquiringAndReleasing: word.wrappingSubtract(value, ordering: .acquiringAndReleasing).oldValue
            case .sequentiallyConsistent: word.wrappingSubtract(value, ordering: .sequentiallyConsistent).oldValue
            }
        }
        @inline(__always) public func or(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 {
            switch order {
            case .relaxed: word.bitwiseOr(bits, ordering: .relaxed).oldValue
            case .acquiring: word.bitwiseOr(bits, ordering: .acquiring).oldValue
            case .releasing: word.bitwiseOr(bits, ordering: .releasing).oldValue
            case .acquiringAndReleasing: word.bitwiseOr(bits, ordering: .acquiringAndReleasing).oldValue
            case .sequentiallyConsistent: word.bitwiseOr(bits, ordering: .sequentiallyConsistent).oldValue
            }
        }
        @inline(__always) public func and(_ bits: UInt64, _ order: UpdateOrder) -> UInt64 {
            switch order {
            case .relaxed: word.bitwiseAnd(bits, ordering: .relaxed).oldValue
            case .acquiring: word.bitwiseAnd(bits, ordering: .acquiring).oldValue
            case .releasing: word.bitwiseAnd(bits, ordering: .releasing).oldValue
            case .acquiringAndReleasing: word.bitwiseAnd(bits, ordering: .acquiringAndReleasing).oldValue
            case .sequentiallyConsistent: word.bitwiseAnd(bits, ordering: .sequentiallyConsistent).oldValue
            }
        }
        @inline(__always) public func compareExchange(_ expected: UInt64, _ value: UInt64, _ order: UpdateOrder) -> Bool {
            switch order {
            case .relaxed:
                word.compareExchange(expected: expected, desired: value, successOrdering: .relaxed, failureOrdering: .relaxed).exchanged
            case .acquiring:
                word.compareExchange(expected: expected, desired: value, successOrdering: .acquiring, failureOrdering: .relaxed).exchanged
            case .releasing:
                word.compareExchange(expected: expected, desired: value, successOrdering: .releasing, failureOrdering: .relaxed).exchanged
            case .acquiringAndReleasing:
                word.compareExchange(expected: expected, desired: value, successOrdering: .acquiringAndReleasing, failureOrdering: .relaxed).exchanged
            case .sequentiallyConsistent:
                word.compareExchange(expected: expected, desired: value, successOrdering: .sequentiallyConsistent, failureOrdering: .relaxed).exchanged
            }
        }
    }

    /// Relaxed, so an ordinary load or store. A plain field that is changed through a shared
    /// reference would lose its write (docs/lld/foundation.md, What the experiment showed).
    public struct Plain: ~Copyable, PlainWord {
        private let word: Atomic<UInt64>
        @inline(__always) init(_ value: UInt64) { word = Atomic(value) }
        @inline(__always) public func load() -> UInt64 { word.load(ordering: .relaxed) }
        @inline(__always) public func store(_ value: UInt64) { word.store(value, ordering: .relaxed) }
    }

    public struct Lock: ~Copyable {
        struct Nothing {}
        let lock: SpinLock<Nothing>
    }

    @inline(__always) public func makeWord(_ name: StaticString, _ value: UInt64) -> Word { Word(value) }
    @inline(__always) public func makePlain(_ name: StaticString, _ value: UInt64) -> Plain { Plain(value) }
    @inline(__always) public func makeLock(_ name: StaticString, _ rank: LockRank) -> Lock {
        Lock(lock: SpinLock(Lock.Nothing(), rank: rank))
    }

    @inline(__always) public func withLock<C: Context & ~Copyable, R>(
        _ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R
    ) -> R {
        lock.lock.withLock(&context) { _, spinning in body(&spinning) }
    }
    @inline(__always) public func masked<R>(_ body: (inout Masked) -> R) -> R { withInterruptsMasked(body) }
    @inline(__always) public func pinned<C: Context & ~Copyable, R>(
        _ context: inout C, _ body: (inout Pinned) -> R
    ) -> R {
        withPinned(&context, body)
    }

    @inline(__always) public func cpu<C: StaysPut & ~Copyable>(_ context: inout C) -> Int { Int(cpuId(&context)) }
    @inline(__always) public func cpuHint() -> Int { Int(Arch.cpuHint()) }

    @inline(__always) public func wait(_ word: borrowing Word, until isDone: (UInt64) -> Bool) {
        while !isDone(word.load(.acquiring)) { processor_pause() }
    }
    @inline(__always) public func fence() { fenceForTableWalkers() }
    public func interrupt(_ cpu: Int, _ kind: InterCpu) { sendInterrupt(to: cpu, kind) }
}

extension KernelWorld: MemoryWorld {
    @inline(__always) public func invalidateHere(_ range: PageRange) { Arch.invalidateHere(range) }
    @inline(__always) public func invalidateHere() { Arch.invalidateHere() }
    @inline(__always) public var remoteInvalidation: RemoteInvalidation { Arch.remoteInvalidation }
    @inline(__always) public func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) { Arch.invalidateOthers(range, cpus) }

    private func word(_ magazine: Magazine, _ word: Int) -> UnsafeMutablePointer<UInt64> {
        precondition(word >= 0 && word < 64)
        // Sound: a magazine is the address of 512 bytes of the kernel's memory, and the word
        // is one of the 64.
        return unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(magazine.rawValue) + 8 * UInt(word))!
    }
    @inline(__always) public func load(_ magazine: Magazine, _ word: Int) -> UInt64 {
        // Sound: see above. Whoever has the magazine has it alone.
        unsafe self.word(magazine, word).pointee
    }
    @inline(__always) public func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) {
        // Sound: as above.
        unsafe self.word(magazine, word).pointee = value
    }
}
