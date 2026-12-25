// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import KernelFoundation
import Synchronization

// Objects whose content is guarded by a lock that stands beside them, which several may share
// and which can be changed while they are in use (docs/lld/vnode-layer.md, Locks on a vnode).
// Vnodes are such objects: their content is the filesystem's node.

/// The lock of one object, or of a group.
public struct GroupLock: Counted, ~Copyable {
    public let references = RefCount()
    fileprivate let lock: SharedLock<Holds>
    public init(reason: StaticString, order: SleepOrder) { lock = SharedLock(Holds(), reason: reason, order: order) }
}

private struct Holds: ~Copyable {
    /// How often it was held exclusively, 0 for never.
    var exclusive: UInt64 = 0
}

/// What an object has of this: which lock is its own, and its content.
public struct Guarded: ~Copyable {
    private struct Locks: ~Copyable {
        var current: Ref<GroupLock>
        /// From the end of this hold on.
        var next: Ref<GroupLock>?
    }
    private let locks: SpinLock<Locks>
    /// Whether there is a next one. Used only under the lock, held exclusively.
    private let isChanging = Atomic<UInt32>(0)
    /// From `Erased.leak`, or 0. Changed only under the lock, held exclusively.
    fileprivate let content: Atomic<UInt>

    public init(_ content: consuming Erased, _ lock: consuming Ref<GroupLock>) {
        self.content = Atomic(content.leak())
        locks = SpinLock(Locks(current: lock, next: nil))
    }

    /// Without content, which whoever makes the object puts in under the lock.
    public init(_ lock: consuming Ref<GroupLock>) {
        content = Atomic(0)
        locks = SpinLock(Locks(current: lock, next: nil))
    }

    deinit {
        let address = content.load(ordering: .relaxed)
        // Sound: from `leak`, and nobody has it any more.
        if address != 0 { _ = unsafe Erased(adopting: address) }
    }

    /// Relaxed: a look by who has not the lock says only what was so.
    public var isEmpty: Bool { content.load(ordering: .relaxed) == 0 }

    fileprivate borrowing func current(_ context: inout Sleepable) -> Ref<GroupLock> {
        locks.withLock(&context) { locks, _ in locks.current.share() }
    }
    fileprivate borrowing func isCurrent(_ other: borrowing Ref<GroupLock>, _ context: inout Sleepable) -> Bool {
        locks.withLock(&context) { locks, _ in locks.current.address == other.address }
    }
    fileprivate borrowing func change(to new: consuming Ref<GroupLock>, _ context: inout Sleepable) {
        var new: Ref<GroupLock>? = new
        // What it takes the place of is dropped after the spin lock.
        let old = locks.withLock(&context) { locks, _ in exchange(&locks.next, with: new.take()) }
        _ = consume old
        isChanging.store(1, ordering: .relaxed)
    }
    /// The last thing under the lock that the object had until now: whoever has the new one
    /// may use the object at once.
    fileprivate borrowing func finishChange(_ context: inout Sleepable) {
        if isChanging.load(ordering: .relaxed) == 0 { return }
        isChanging.store(0, ordering: .relaxed)
        let old = locks.withLock(&context) { (locks, _) -> Ref<GroupLock>? in
            guard let next = locks.next.take() else { return nil }
            return exchange(&locks.current, with: next)
        }
        _ = consume old
    }
}

public protocol GroupLocked: Counted, ~Copyable {
    var guarded: Guarded { borrow }
    /// After each hold of the lock, just before it is let go. The object may note here what
    /// it must know without the lock.
    static func willUnlock(_ held: borrowing Held<Self, UnknownContent>)
}

extension GroupLocked where Self: ~Copyable {
    public static func willUnlock(_ held: borrowing Held<Self, UnknownContent>) {}
}

/// Names a type of content. It is what a `Held` is known by.
public protocol ContentKind { associatedtype Content: ~Copyable }

/// Nobody has said yet what the content is.
public enum UnknownContent: ContentKind { public typealias Content = Never }

/// An object whose lock the running thread holds: exclusively, if this can be had `inout`.
/// It cannot be kept.
@safe public struct Held<Object: GroupLocked & ~Copyable, Kind: ContentKind>: ~Copyable, ~Escapable {
    fileprivate let address: UInt
    /// Which exclusive hold of the lock this is, so that what was found under one is not used
    /// under another. 0: it is held shared.
    public let hold: UInt64

    /// The object stays and is locked for as long as this lives, exclusively if `hold` is not
    /// 0. Its content is of the kind, and is there unless that is `UnknownContent`.
    @_lifetime(immortal)
    @unsafe fileprivate init(_ address: UInt, hold: UInt64) {
        self.address = address
        self.hold = hold
    }

    public var object: Object {
        // Sound: as `init` says. An object that is counted has a `RefCount`, which holds an
        // atomic, so its borrow is its address and not a copy.
        @_unsafeSelfDependentResult borrow { unsafe UnsafePointer<Object>(bitPattern: address)!.pointee }
    }
    /// The same for objects that are the same.
    public var identity: UInt { address }

    public var isEmpty: Bool { object.guarded.isEmpty }

    /// Lends it with the type of its content. A panic if it has another, or none.
    public borrowing func with<Other: ContentKind, R: ~Copyable, E: Error>(
        _: Other.Type, _ body: (borrowing Held<Object, Other>) throws(E) -> R
    ) throws(E) -> R {
        check(Other.self)
        // Sound: the same object, as long as this is borrowed, and the type was checked.
        let held = unsafe Held<Object, Other>(address, hold: hold)
        return try body(held)
    }

    public mutating func withChange<Other: ContentKind, R: ~Copyable, E: Error>(
        _: Other.Type, _ body: (inout Held<Object, Other>) throws(E) -> R
    ) throws(E) -> R {
        check(Other.self)
        // Sound: the same, and nobody else has a way to the object through this meanwhile.
        var held = unsafe Held<Object, Other>(address, hold: hold)
        return try body(&held)
    }

    private borrowing func check<Other: ContentKind>(_: Other.Type) {
        let content = object.guarded.content.load(ordering: .relaxed)
        // Sound: the content's address, which stays while the lock is held.
        guard content != 0, unsafe Erased.holds(Other.Content.self, at: content) else {
            panic("what is guarded is of another type")
        }
    }

    public var content: Kind.Content {
        // Sound: there is content, by `init`. It stays while the lock is held, and whoever
        // changes it has this `inout`, and so the lock exclusively.
        @_unsafeSelfDependentResult borrow { unsafe Erased.place(of: Kind.Content.self, at: object.guarded.content.load(ordering: .relaxed)).pointee }
        // Sound: the same.
        @_unsafeSelfDependentResult mutate { unsafe &Erased.place(of: Kind.Content.self, at: object.guarded.content.load(ordering: .relaxed)).pointee }
    }
}

extension Held where Kind == UnknownContent, Object: ~Copyable {
    /// Takes the content out: from now on the object is empty.
    public mutating func takeContent() -> Erased? {
        precondition(hold != 0, "content is taken under a shared lock")
        let address = object.guarded.content.exchange(0, ordering: .relaxed)
        // Sound: from `leak`, and taken out for good.
        return address == 0 ? nil : unsafe Erased(adopting: address)
    }

    /// Fills an object that is empty, which whoever makes it does before anybody can find it.
    public mutating func putContent(_ content: consuming Erased) {
        precondition(hold != 0 && isEmpty, "content is put where it cannot be")
        object.guarded.content.store(content.leak(), ordering: .relaxed)
    }

    // From the end of this hold on the object has another lock: not before, since whoever
    // has that one may use the object. A second change takes the place of the first.

    /// The lock of `other`, which the caller holds.
    public mutating func join(_ other: borrowing Held<Object, UnknownContent>, _ context: inout Sleepable) {
        precondition(hold != 0, "a lock is changed under a shared lock")
        object.guarded.change(to: other.object.guarded.current(&context), &context)
    }
    /// A lock of its own.
    public mutating func leave(for lock: consuming Ref<GroupLock>, _ context: inout Sleepable) {
        precondition(hold != 0, "a lock is changed under a shared lock")
        object.guarded.change(to: lock, &context)
    }
    /// Whether this hold is one of `other`, too. As long as it lasts, that does not become
    /// true, unless the caller lets `other` join.
    public borrowing func covers(_ other: borrowing Object, _ context: inout Sleepable) -> Bool {
        other.guarded.isCurrent(object.guarded.current(&context), &context)
    }
}

/// Up to four held objects, lent one or two at a time by their numbers, 0 for the first.
@safe public struct HeldSet<Object: GroupLocked & ~Copyable>: ~Copyable, ~Escapable {
    private var places = InlineArray<4, (UInt, UInt64)>(repeating: (0, 0))
    public private(set) var count = 1

    @_lifetime(&first)
    public init(_ first: inout Held<Object, UnknownContent>) {
        precondition(first.hold != 0, "a set of objects that are held shared")
        places[0] = (first.address, first.hold)
    }

    /// A panic for one that is in it already.
    @_lifetime(self: copy self, &next)
    public mutating func add(_ next: inout Held<Object, UnknownContent>) {
        precondition(next.hold != 0 && count < 4, "a set of objects that are held shared, or too many")
        for index in 0..<count where places[index].0 == next.address { panic("one object twice in a set") }
        places[count] = (next.address, next.hold)
        count += 1
    }

    private func place(_ index: Int) -> (UInt, UInt64) {
        precondition(index >= 0 && index < count, "a set has no such object")
        return places[index]
    }

    public mutating func with<R: ~Copyable, E: Error>(
        _ index: Int, _ body: (inout Held<Object, UnknownContent>) throws(E) -> R
    ) throws(E) -> R {
        let (address, hold) = place(index)
        // Sound: it was given exclusively for as long as this set lives, which is lent out
        // for the time of `body`.
        var held = unsafe Held<Object, UnknownContent>(address, hold: hold)
        return try body(&held)
    }

    public mutating func with<R: ~Copyable, E: Error>(
        _ first: Int, _ second: Int,
        _ body: (inout Held<Object, UnknownContent>, inout Held<Object, UnknownContent>) throws(E) -> R
    ) throws(E) -> R {
        precondition(first != second, "a set lends one object twice")
        let one = place(first), two = place(second)
        // Sound: as above, and no object is twice in a set.
        var a = unsafe Held<Object, UnknownContent>(one.0, hold: one.1)
        // Sound: the same.
        var b = unsafe Held<Object, UnknownContent>(two.0, hold: two.1)
        return try body(&a, &b)
    }
}

/// What a try with one lock came to.
private enum Attempt<R: ~Copyable>: ~Copyable {
    case done(R)
    /// The object has another lock by now.
    case moved
}

extension GroupLocked where Self: ~Copyable {
    /// It has a `RefCount`, so it stays where it is while it is borrowed.
    private borrowing func place() -> UInt { withUnsafePointer(to: self) { UInt(bitPattern: $0) } }

    /// Lends the object while its lock is held shared. It is not recursive: a second time is a
    /// panic.
    public borrowing func withShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing Held<Self, UnknownContent>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        let address = place()
        while true {
            let lock = guarded.current(&context)
            let attempt = try lock.object.lock.withShared(&context) { (_, context) throws(E) -> Attempt<R> in
                if !guarded.isCurrent(lock, &context) { return .moved }
                // Sound: this object, whose lock is held until the closure returns.
                let held = unsafe Held<Self, UnknownContent>(address, hold: 0)
                defer { Self.willUnlock(held) }
                return .done(try body(held, &context))
            }
            if case .done(let result) = consume attempt { return result }
        }
    }

    public borrowing func withExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout Held<Self, UnknownContent>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        let address = place()
        while true {
            let lock = guarded.current(&context)
            let attempt = try lock.object.lock.withExclusive(&context) { (holds, context) throws(E) -> Attempt<R> in
                if !guarded.isCurrent(lock, &context) { return .moved }
                holds.exclusive += 1
                // Sound: the same.
                var held = unsafe Held<Self, UnknownContent>(address, hold: holds.exclusive)
                defer {
                    Self.willUnlock(held)
                    guarded.finishChange(&context)
                }
                return .done(try body(&held, &context))
            }
            if case .done(let result) = consume attempt { return result }
        }
    }

    /// Without waiting, and so in any order: nil when the lock is not to be had at once.
    public borrowing func tryExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout Held<Self, UnknownContent>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R? {
        let address = place()
        while true {
            let lock = guarded.current(&context)
            let attempt = try lock.object.lock.tryExclusive(&context) { (holds, context) throws(E) -> Attempt<R> in
                if !guarded.isCurrent(lock, &context) { return .moved }
                holds.exclusive += 1
                // Sound: the same.
                var held = unsafe Held<Self, UnknownContent>(address, hold: holds.exclusive)
                defer {
                    Self.willUnlock(held)
                    guarded.finishChange(&context)
                }
                return .done(try body(&held, &context))
            }
            guard let tried = consume attempt else { return nil }
            if case .done(let result) = consume tried { return result }
        }
    }

    /// This object and `other`, both exclusively: the lock with the lower address first, and
    /// once if one lock is both's. All who hold two that have no other order take them so.
    /// A panic for one object twice.
    public borrowing func withExclusive<R: ~Copyable, E: Error>(
        and other: borrowing Self, _ context: inout Sleepable,
        _ body: (inout Held<Self, UnknownContent>, inout Held<Self, UnknownContent>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        precondition(place() != other.place(), "one object is locked twice")
        while true {
            let mine = guarded.current(&context)
            let theirs = other.guarded.current(&context)
            let attempt: Attempt<R>
            if mine.address <= theirs.address {
                attempt = try attemptBoth(other, mine, theirs, isMineFirst: true, &context, body)
            } else {
                attempt = try attemptBoth(other, theirs, mine, isMineFirst: false, &context, body)
            }
            if case .done(let result) = consume attempt { return result }
        }
    }

    private borrowing func attemptBoth<R: ~Copyable, E: Error>(
        _ other: borrowing Self, _ lead: borrowing Ref<GroupLock>, _ tail: borrowing Ref<GroupLock>, isMineFirst: Bool,
        _ context: inout Sleepable,
        _ body: (inout Held<Self, UnknownContent>, inout Held<Self, UnknownContent>, inout Sleepable) throws(E) -> R
    ) throws(E) -> Attempt<R> {
        try lead.object.lock.withExclusive(&context) { (first, context) throws(E) -> Attempt<R> in
            if lead.address == tail.address {
                if !guarded.isCurrent(lead, &context) || !other.guarded.isCurrent(lead, &context) { return .moved }
                first.exclusive += 1
                return .done(try holding(other, first.exclusive, first.exclusive, &context, body))
            }
            return try tail.object.lock.withExclusive(&context) { (second, context) throws(E) -> Attempt<R> in
                // Each still has the lock that it was found with, or the order is not kept.
                let isKept = isMineFirst
                    ? guarded.isCurrent(lead, &context) && other.guarded.isCurrent(tail, &context)
                    : guarded.isCurrent(tail, &context) && other.guarded.isCurrent(lead, &context)
                if !isKept { return .moved }
                first.exclusive += 1
                second.exclusive += 1
                let mine = isMineFirst ? first.exclusive : second.exclusive
                let theirs = isMineFirst ? second.exclusive : first.exclusive
                return .done(try holding(other, mine, theirs, &context, body))
            }
        }
    }

    private borrowing func holding<R: ~Copyable, E: Error>(
        _ other: borrowing Self, _ mine: UInt64, _ theirs: UInt64, _ context: inout Sleepable,
        _ body: (inout Held<Self, UnknownContent>, inout Held<Self, UnknownContent>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        // Sound: this object, whose lock the caller holds until this returns.
        var one = unsafe Held<Self, UnknownContent>(place(), hold: mine)
        // Sound: the same for the other, which is another object.
        var two = unsafe Held<Self, UnknownContent>(other.place(), hold: theirs)
        defer {
            Self.willUnlock(one)
            guarded.finishChange(&context)
            Self.willUnlock(two)
            other.guarded.finishChange(&context)
        }
        return try body(&one, &two, &context)
    }
}
#endif
