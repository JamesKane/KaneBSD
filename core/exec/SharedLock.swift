// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Many readers or one writer (docs/lld/threads.md, Locks that sleep): a sleep lock, the
// *gate*, a count of readers, and a place for one writer to wait.
//
// A reader holds the gate only to count itself. A writer keeps it, so a waiting writer keeps
// new readers out, at most one writer waits, and all who wait for the lock lend to it. Nobody
// lends to readers.

/// Where the count of readers is: a spin lock that guards it, and a place to wait under that
/// lock. The kernel has `SpinLock.wait`; a model brings its own.
public protocol ReaderCount: ~Copyable {
    associatedtype World: ExecWorld

    /// Runs `body` under the spin lock. When it returns true, the writer that waits is woken.
    borrowing func change(_ context: inout Sleepable, _ body: (borrowing World.Plain) -> Bool)
    /// Returns when `isDone`, asked under the spin lock, says true. Until then it sleeps, and
    /// asks again after each wake-up.
    borrowing func sleep(_ context: inout Sleepable, until isDone: (borrowing World.Plain) -> Bool)
}

/// The two ways in and out, in any world. `number` is that of the gate.
public struct SharedLockSteps<Count: ReaderCount & ~Copyable>: ~Copyable {
    public typealias Report = (ThreadRef, UInt64, ThreadRef) -> Void

    public let gate: SleepLockWord<Count.World>

    public init(_ world: Count.World, reason: StaticString = "lock", spins: Int = SleepLockWord<Count.World>.defaultSpins) {
        gate = SleepLockWord(world, reason: reason, spins: spins)
    }

    public func enterShared(
        _ world: Count.World, _ readers: borrowing Count, _ number: UInt64, _ context: inout Sleepable, report: Report
    ) {
        gate.take(world, number, &context, report: report)
        readers.change(&context) { count in
            count.store(count.load() + 1)
            return false
        }
        gate.release(world, number, &context)
    }

    /// Never waits. It may also fail for a moment while another reader counts itself.
    public func tryEnterShared(
        _ world: Count.World, _ readers: borrowing Count, _ number: UInt64, _ context: inout Sleepable
    ) -> Bool {
        if !gate.tryTake(world) { return false }
        readers.change(&context) { count in
            count.store(count.load() + 1)
            return false
        }
        gate.release(world, number, &context)
        return true
    }

    /// Never waits, and may fail as `tryEnterShared` does.
    public func tryEnterExclusive(
        _ world: Count.World, _ readers: borrowing Count, _ number: UInt64, _ context: inout Sleepable
    ) -> Bool {
        if !gate.tryTake(world) { return false }
        // With the gate held, the count only falls.
        var isAlone = false
        readers.change(&context) { count in
            isAlone = count.load() == 0
            return false
        }
        if !isAlone { gate.release(world, number, &context) }
        return isAlone
    }

    /// Without the gate, which a writer that waits for this has.
    public func leaveShared(_ readers: borrowing Count, _ context: inout Sleepable) {
        readers.change(&context) { count in
            let left = count.load() - 1
            count.store(left)
            return left == 0
        }
    }

    public func enterExclusive(
        _ world: Count.World, _ readers: borrowing Count, _ number: UInt64, _ context: inout Sleepable, report: Report
    ) {
        gate.take(world, number, &context, report: report)
        readers.sleep(&context) { count in count.load() == 0 }
    }

    public func leaveExclusive(_ world: Count.World, _ number: UInt64, _ context: inout Sleepable) {
        gate.release(world, number, &context)
    }
}

#if hasFeature(Embedded)
/// The count, and the writer that waits for it to reach zero.
struct Readers: ~Copyable, Waitable {
    var waiters = WaitList()
    let count = KernelWorld().makePlain("readers", 0)
}

struct KernelReaderCount: ~Copyable, ReaderCount {
    typealias World = KernelWorld

    private let readers: SpinLock<Readers>
    private let reason: StaticString

    init(reason: StaticString) {
        readers = SpinLock(Readers())
        self.reason = reason
    }

    borrowing func change(_ context: inout Sleepable, _ body: (borrowing KernelWorld.Plain) -> Bool) {
        readers.withLock(&context) { readers, spinning in
            if body(readers.count) { readers.waiters.wakeOne(&spinning) }
        }
    }

    borrowing func sleep(_ context: inout Sleepable, until isDone: (borrowing KernelWorld.Plain) -> Bool) {
        do throws(Errno) {
            try readers.wait(&context, reason: reason, deadline: nil) { readers, _ -> Void? in
                isDone(readers.count) ? () : nil
            }
        } catch {
            panic("a wait without a deadline has failed")
        }
    }
}

/// A lock that owns the value it guards, for many readers or one writer, whose waiters sleep.
/// It is not recursive: whoever reads and takes it again may wait for a writer that waits for it.
public struct SharedLock<Value: ~Copyable>: ~Copyable, @unchecked Sendable {
    private let steps: SharedLockSteps<KernelReaderCount>
    private let readers: KernelReaderCount
    private let cell: Cell<Value>
    private let order: SleepOrder?

    /// `order`: as for a `SleepLock`.
    public init(_ value: consuming Value, reason: StaticString = "lock", order: SleepOrder? = nil) {
        self.order = order
        steps = SharedLockSteps(KernelWorld(), reason: reason)
        readers = KernelReaderCount(reason: reason)
        cell = Cell(value)
    }

    /// What the lending code knows the gate by: the lock's address, as in `SleepLock`.
    private borrowing func number() -> UInt64 {
        withUnsafePointer(to: self) { UInt64(UInt(bitPattern: $0)) }
    }

    // Taking and giving back are functions of their own, not inlined: who holds several locks
    // is nested in as many calls, and a kernel stack has 16 KiB.

    /// For `GroupLocked` too, which cannot nest one closure in another for that reason. Each
    /// `enter`, and each `tryEnter` that says true, has its `leave`.
    @inline(never) borrowing func enterShared(_ context: inout Sleepable) {
        let number = number()
        willTake(order, number)
        steps.enterShared(KernelWorld(), readers, number, &context, report: reportWaiting)
    }
    @inline(never) borrowing func leaveShared(_ context: inout Sleepable) {
        steps.leaveShared(readers, &context)
        hasReleased(order, number())
    }
    @inline(never) borrowing func enterExclusive(_ context: inout Sleepable) {
        let number = number()
        willTake(order, number)
        steps.enterExclusive(KernelWorld(), readers, number, &context, report: reportWaiting)
    }
    @inline(never) borrowing func leaveExclusive(_ context: inout Sleepable) {
        let number = number()
        steps.leaveExclusive(KernelWorld(), number, &context)
        hasReleased(order, number)
    }
    @inline(never) borrowing func tryEnterShared(_ context: inout Sleepable) -> Bool {
        let number = number()
        if !steps.tryEnterShared(KernelWorld(), readers, number, &context) { return false }
        hasTaken(order, number)
        return true
    }
    @inline(never) borrowing func tryEnterExclusive(_ context: inout Sleepable) -> Bool {
        let number = number()
        if !steps.tryEnterExclusive(KernelWorld(), readers, number, &context) { return false }
        hasTaken(order, number)
        return true
    }
    /// The value, for who has entered exclusively and not left, once at a time.
    @unsafe borrowing func withEntered<R>(_ body: (inout Value) -> R) -> R {
        // Sound: the caller promises that this is the only access.
        unsafe cell.withValue(body)
    }

    public borrowing func withShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing Value, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        enterShared(&context)
        defer { leaveShared(&context) }
        // Sound: a writer waits until no reader is counted, and nobody changes the value
        // meanwhile.
        return try unsafe cell.withSharedValue { (value) throws(E) -> R in try body(value, &context) }
    }

    public borrowing func withExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout Value, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        enterExclusive(&context)
        defer { leaveExclusive(&context) }
        // Sound: the gate is held and no reader is counted, so this is the only access.
        return try unsafe cell.withValue { (value) throws(E) -> R in try body(&value, &context) }
    }

    /// `withShared` without waiting: nil, and `body` has not run, when the lock is not to be
    /// had at once. It may be used in any order.
    public borrowing func tryShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing Value, inout Sleepable) throws(E) -> R
    ) throws(E) -> R? {
        if !tryEnterShared(&context) { return nil }
        defer { leaveShared(&context) }
        // Sound: as in `withShared`, this reader is counted.
        return try unsafe cell.withSharedValue { (value) throws(E) -> R in try body(value, &context) }
    }

    /// `withExclusive` without waiting, as `tryShared`.
    public borrowing func tryExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout Value, inout Sleepable) throws(E) -> R
    ) throws(E) -> R? {
        if !tryEnterExclusive(&context) { return nil }
        defer { leaveExclusive(&context) }
        // Sound: as in `withExclusive`, the gate is held and no reader is counted.
        return try unsafe cell.withValue { (value) throws(E) -> R in try body(&value, &context) }
    }
}
#endif
