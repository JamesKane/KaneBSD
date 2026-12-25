// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Synchronization

// Objects whose end may sleep (docs/lld/address-spaces.md, Uses). A `Ref` keeps an object's
// memory. A `Use` keeps the object at work, and its end has a context.

/// How many uses an object has. It sticks near its limit, as `RefCount` does.
public struct UseCount: ~Copyable {
    private let count: Atomic<UInt32>
    // Its place among what was dropped, guarded by the ender's lock.
    fileprivate let next = Atomic<UInt>(0)
    fileprivate let object = Atomic<UInt>(0)
    fileprivate let finish = Atomic<UInt>(0)

    private static var saturated: UInt32 { 3 << 30 }

    /// One use: that of whoever makes the object.
    public init() { count = Atomic(1) }
    init(startingAt value: UInt32) { count = Atomic(value) }

    /// How many there are, for whoever holds the object's lock and so knows that none is
    /// added from 0, and that the last does not go.
    // Acquiring: whoever finds that it has the only one sees what the others did.
    public var value: UInt32 { count.load(ordering: .acquiring) }

    /// The newest count, which `value` need not be while others give theirs back without a
    /// lock. Whoever reads it also sees what they did before. For who holds the object's lock
    /// and decides by the exact number.
    // An add of nothing: a load may read an older value, an update may not.
    public var newest: UInt32 { count.wrappingAdd(0, ordering: .acquiring).oldValue }

    /// The caller has a use, or holds the object's lock.
    func add() {
        // Relaxed: as in `RefCount`. From 0, the object's lock orders it.
        let old = count.wrappingAdd(1, ordering: .relaxed).oldValue
        if old >= 1 << 31 { count.store(Self.saturated, ordering: .relaxed) }
    }

    /// Gives one back if there is another. False: the caller's was the last, and still counts.
    /// `Use` does it, and an object may, under its lock, for a use that it has taken over.
    public func giveBackUnlessLast() -> Bool {
        var old = count.load(ordering: .relaxed)
        while old > 1 {
            // The object leaks, and is never ended while in use.
            if old >= 1 << 31 { return true }
            // Releasing: what was done through this use comes before the end.
            let (exchanged, now) = count.weakCompareExchange(
                expected: old, desired: old - 1, successOrdering: .releasing, failureOrdering: .relaxed)
            if exchanged { return true }
            old = now
        }
        precondition(old == 1, "a use is given back that was not counted")
        return false
    }

    /// For `giveBackLast`, under the object's lock. True when none is left. False when
    /// somebody has added one since, and then there is nothing to end.
    public func giveBack(_: inout Spinning) -> Bool {
        // Releasing for another's end, acquiring for ours.
        let old = count.wrappingSubtract(1, ordering: .acquiringAndReleasing).oldValue
        precondition(old != 0, "a use is given back that was not counted")
        return old == 1
    }

    #if hasFeature(Embedded)
    // Only the address. It holds atomics, so a borrow is not a copy, and it stays
    // where it is as long as its object.
    fileprivate borrowing func place() -> UInt { withUnsafePointer(to: self) { UInt(bitPattern: $0) } }
    #endif
}

/// An object that is used, and is ended by its last use.
public protocol Used: Counted, ~Copyable {
    var uses: UseCount { borrow }
    /// The last use, unless there is another by now. The object asks `uses.giveBack` under its
    /// own lock, and changes its state there, too. If that says true, it ends what it has.
    static func giveBackLast(_ object: consuming Ref<Self>, _ context: inout Sleepable)
    /// The last use was dropped, where nothing can sleep. By default the ender ends it soon.
    static func dropLast(_ object: consuming Ref<Self>)
}

#if hasFeature(Embedded)
/// One use of an object, with a reference to it. `end` gives it back. Dropping it is allowed,
/// also under a spin lock of a rank below `enders`.
@frozen public struct Use<Object: Used & ~Copyable>: ~Copyable, @unchecked Sendable {
    // An address: Swift has no `discard self` for a type that stores a `Ref`.
    private let address: UInt

    /// The first use of a new object, which its count has already.
    public init(new object: consuming Ref<Object>) { address = object.leak() }

    /// Another use for somebody who has only found the object. The object's lock is held, and
    /// its state allows it.
    public init(adding object: borrowing Ref<Object>, _: inout Spinning) {
        object.object.uses.add()
        address = object.share().leak()
    }

    private init(counted object: consuming Ref<Object>) { address = object.leak() }

    /// Of a use that `leak` gave, and that nobody else adopts.
    @unsafe public init(adopting address: UInt) { self.address = address }

    /// The use now belongs to whoever writes the address down, as in another object.
    public consuming func leak() -> UInt {
        let address = address
        discard self
        return address
    }

    /// Where the object is.
    public var objectAddress: UInt { address }

    /// Gives it back if there is another. Otherwise the reference of the last one, which
    /// still counts: the caller ends the object as `giveBackLast` does.
    public consuming func endUnlessLast() -> Ref<Object>? {
        // Sound: this use's reference, which nobody else has, and `deinit` does not run.
        let reference = unsafe Ref<Object>(adopting: address)
        discard self
        if reference.object.uses.giveBackUnlessLast() { return nil }
        return reference
    }

    public var object: Object {
        // Sound: the address is of an object that this use has a reference to.
        @_unsafeSelfDependentResult borrow { unsafe UnsafePointer<Object>(bitPattern: address)!.pointee }
    }

    /// Another use, for somebody else.
    public borrowing func share() -> Use {
        object.uses.add()
        return Use(counted: reference())
    }

    /// The object without the use.
    public borrowing func reference() -> Ref<Object> {
        // Sound: this use's own reference, which is written down again below.
        let mine = unsafe Ref<Object>(adopting: address)
        let another = mine.share()
        _ = mine.leak()
        return another
    }

    /// Gives it back. If it is the last, the object is ended here.
    public consuming func end(_ context: inout Sleepable) {
        // Sound: this use's reference, which nobody else has, and `deinit` does not run.
        let reference = unsafe Ref<Object>(adopting: address)
        discard self
        if reference.object.uses.giveBackUnlessLast() { return }
        Object.giveBackLast(reference, &context)
    }

    deinit {
        // Sound: as in `end`.
        let reference = unsafe Ref<Object>(adopting: address)
        if reference.object.uses.giveBackUnlessLast() { return }
        Object.dropLast(reference)
    }
}

extension Used where Self: ~Copyable {
    public static func dropLast(_ object: consuming Ref<Self>) { ender.value.put(object) }
}

// MARK: The ender

/// What it calls for each: the object's address, which has a reference in it.
private typealias Finish = @convention(thin) (UInt, inout Sleepable) -> Void

private struct Thick { let function: (UInt, inout Sleepable) -> Void }

/// As `thinEntry` does for threads.
private func finishCode<Object: Used & ~Copyable>(_: Object.Type) -> UInt {
    let thick = Thick(function: { address, context in
        // Sound: `put` leaked it for this one call.
        Object.giveBackLast(unsafe Ref<Object>(adopting: address), &context)
    })
    // Sound: a function value is its code and its context, here two words.
    let words = unsafe unsafeBitCast(thick, to: (UInt, UInt).self)
    precondition(words.1 == 0, "an end that captures")
    return words.0
}

/// Objects whose last use was dropped, oldest first, by the addresses of their counts.
private struct Dropped: Waitable, ~Copyable {
    var first: UInt = 0
    var last: UInt = 0
    var put: UInt64 = 0
    var ended: UInt64 = 0
    /// The ender, and those who wait for it.
    let waiters = WaitList()
}

/// The thread that ends what was dropped. It holds nothing while it does.
struct Ender: ~Copyable {
    private let dropped = SpinLock(Dropped(), rank: .enders)
    let thread = Atomic<UInt64>(0)

    private func count(_ place: UInt) -> UnsafePointer<UseCount> {
        // Sound: on the list, so its object has a reference that was leaked for it.
        unsafe UnsafePointer(bitPattern: place)!
    }

    /// The use still counts, so nobody drops the last one again before this has ended it.
    func put<Object: Used & ~Copyable>(_ object: consuming Ref<Object>) {
        let place = object.object.uses.place()
        object.object.uses.finish.store(finishCode(Object.self), ordering: .relaxed)
        object.object.uses.next.store(0, ordering: .relaxed)
        let address = object.leak()
        // Sound: the reference that was just leaked.
        unsafe count(place).pointee.object.store(address, ordering: .relaxed)
        withInterruptsMasked { masked in
            dropped.withLock(&masked) { dropped, spinning in
                if dropped.last == 0 {
                    dropped.first = place
                } else {
                    // Sound: the last of the list.
                    unsafe count(dropped.last).pointee.next.store(place, ordering: .relaxed)
                }
                dropped.last = place
                dropped.put += 1
                dropped.waiters.wakeAll(&spinning)
            }
        }
    }

    /// Waits for something to end, and ends all that is there.
    func work(_ context: inout Sleepable) {
        var place = take(&context)
        while place != 0 {
            // Sound: taken off the list, so it is ours, and its object is still there.
            let next = unsafe count(place).pointee.next.load(ordering: .relaxed)
            // Sound: the same.
            let object = unsafe count(place).pointee.object.load(ordering: .relaxed)
            // Sound: the same, and `put` wrote the code of a function of this type.
            let finish = unsafe unsafeBitCast(count(place).pointee.finish.load(ordering: .relaxed), to: Finish.self)
            finish(object, &context)
            // Nothing of the object is used from here on.
            dropped.withLock(&context) { dropped, spinning in
                dropped.ended += 1
                dropped.waiters.wakeAll(&spinning)
            }
            place = next
        }
    }

    /// The whole list, once there is one.
    private func take(_ context: inout Sleepable) -> UInt {
        do throws(Errno) {
            return try dropped.wait(&context, reason: "ending", deadline: nil) { dropped, _ in
                if dropped.first == 0 { return nil }
                let all = dropped.first
                (dropped.first, dropped.last) = (0, 0)
                return all
            }
        } catch {
            panic("a wait without a deadline timed out")
        }
    }

    func finish(_ context: inout Sleepable) {
        // Relaxed: the ender would see its own store.
        precondition(thread.load(ordering: .relaxed) != KernelWorld().currentThread().rawValue, "the ender waits for itself")
        let until = dropped.withLock(&context) { dropped, _ in dropped.put }
        do throws(Errno) {
            // It ends them in the order in which they were dropped.
            try dropped.wait(&context, reason: "ending", deadline: nil) { dropped, _ -> Void? in
                dropped.ended >= until ? () : nil
            }
        } catch {
            panic("a wait without a deadline timed out")
        }
    }

    func total(_ context: inout Sleepable) -> UInt64 { dropped.withLock(&context) { dropped, _ in dropped.put } }
}

private let ender = Late<Ender>()

private struct Ending: ThreadBody {
    struct Nothing: Counted, ~Copyable {
        let references = RefCount()
    }
    static func run(_ nothing: consuming Ref<Nothing>, _ context: inout Sleepable) {
        _ = consume nothing
        ender.value.thread.store(KernelWorld().currentThread().rawValue, ordering: .relaxed)
        while true { ender.value.work(&context) }
    }
}

/// Before the first `Use` is made, and after the threads.
public func startEnder(_ context: inout Sleepable) throws(Errno) {
    try ender.start(Ender())
    guard let nothing = Ref(Ending.Nothing()) else { throw .ENOMEM }
    let thread = try spawn(Ending.self, nothing, "ender", priority: 88, &context)
    _ = consume thread
}

/// Whether the running thread is the ender, which must not wait for what others hold.
public func isOnEnder() -> Bool {
    // Relaxed: the ender would see its own store.
    ender.value.thread.load(ordering: .relaxed) == KernelWorld().currentThread().rawValue
}

/// Returns when everything that was dropped before is ended. The caller holds nothing that an
/// end may need, and is not itself the ender.
public func finishDropped(_ context: inout Sleepable) { ender.value.finish(&context) }

/// How many last uses were dropped, and so left to the ender.
public func droppedUses(_ context: inout Sleepable) -> UInt64 { ender.value.total(&context) }
#endif
