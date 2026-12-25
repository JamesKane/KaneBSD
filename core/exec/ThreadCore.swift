// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What the code of threads that races is written against: the words of a thread, those of a
// CPU, and the world that has both (docs/lld/threads.md).

/// A thread, as an address in the kernel and an even number in the checker. It keeps nothing alive:
/// each use says why the thread is still there.
public struct ThreadRef: Equatable, Sendable {
    public let rawValue: UInt64
    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    public static var none: ThreadRef { ThreadRef(0) }
}

/// A CPU by our number, or none: in a word, 0 is none, and any other is the number plus one.
public enum CpuField {
    public static var none: UInt64 { 0 }
    @inline(__always) public static func of(_ cpu: Int) -> UInt64 { UInt64(cpu) + 1 }
    @inline(__always) public static func cpu(_ field: UInt64) -> Int? { field == 0 ? nil : Int(field) - 1 }
}

public enum ThreadState: UInt64, Sendable { case ready, running, waiting, dead }

/// The state of a wait: the low byte of `ThreadCore.wait`. While it is `waiting`, the bits of
/// `Attention` that may end the wait stand above it, in the same word, so that one exchange
/// decides both. Whoever changes it from `waiting` has woken the thread. So a waker, a timer
/// and a poster load the word, look at its state, and exchange exactly what they have read
/// (`Exec.endWait`); what they put there has no bits.
public enum WaitState: UInt64, Sendable {
    case none, waiting, woken, timedOut, interrupted

    public static func state(_ word: UInt64) -> UInt64 { word & 0xff }
    public static func mask(_ word: UInt64) -> UInt64 { word >> 8 }
    /// The word of a wait that the bits of `mask` may end.
    public static func waiting(endsFor mask: UInt64) -> UInt64 { waiting.rawValue | mask << 8 }
}

public struct ThreadCore<W: ExecWorld>: ~Copyable {
    /// Its own timer, for a wait with a deadline. Only the thread itself puts it into a heap,
    /// that of the CPU it is on. First: see `KernelWorld`'s timers.
    public let timer: TimerNode<W>
    /// A `ThreadState`, for whoever looks. Nothing decides by it.
    public let state: W.Word
    /// The CPU whose registers hold it.
    public let onCpu: W.Word
    /// The CPU in whose run queue it is. Written only under that queue's lock.
    public let queuedOn: W.Word
    /// A `WaitState`, and its mask.
    public let wait: W.Word
    /// `Attention`'s bits. Anybody sets them, and only the thread itself clears them.
    public let attention: W.Word
    /// 0 to 255, lower is sooner. Changed only under the lending lock.
    public let basePriority: W.Word
    public let priority: W.Word
    /// Only the thread itself writes it.
    public let pinCount: W.Word
    /// The only CPU that it may run on.
    public let boundTo: W.Word
    /// Where it ran last. A hint.
    public let lastCpu: W.Word
    /// What it waits for: up to 8 characters, the first in the low byte. For whoever looks.
    public let reason: W.Word

    // Guarded by the lock of the run queue that it is in.
    public let runNext: W.Plain
    public let runPrevious: W.Plain
    /// The priority under which it was inserted.
    public let queuedPriority: W.Plain
    /// What is left of its time slice, after it was preempted. 0: it gets a whole one.
    public let sliceLeft: W.Plain

    // Guarded by the lock of the object on whose wait list it is.
    public let waitNext: W.Plain
    public let waitPrevious: W.Plain
    /// 1 while it is on a wait list.
    public let isListed: W.Plain

    // Guarded by the lending lock.
    /// The lock that it waits for, as its address, or 0.
    public let blockedOn: W.Plain
    /// Whom it lends to.
    public let lendsTo: W.Plain
    /// Those who lend to it, and its own place among another's.
    public let firstLender: W.Plain
    public let lenderNext: W.Plain
    public let lenderPrevious: W.Plain

    public init(_ world: W, priority: UInt8, boundTo cpu: Int? = nil) {
        state = world.makeWord("state", ThreadState.ready.rawValue)
        onCpu = world.makeWord("on cpu", CpuField.none)
        queuedOn = world.makeWord("queued on", CpuField.none)
        wait = world.makeWord("wait", WaitState.none.rawValue)
        attention = world.makeWord("attention", 0)
        basePriority = world.makeWord("base priority", UInt64(priority))
        self.priority = world.makeWord("priority", UInt64(priority))
        pinCount = world.makeWord("pin count", 0)
        boundTo = world.makeWord("bound to", cpu.map(CpuField.of) ?? CpuField.none)
        lastCpu = world.makeWord("last cpu", CpuField.none)
        reason = world.makeWord("reason", 0)
        runNext = world.makePlain("run next", 0)
        runPrevious = world.makePlain("run previous", 0)
        queuedPriority = world.makePlain("queued priority", 0)
        sliceLeft = world.makePlain("slice left", 0)
        waitNext = world.makePlain("wait next", 0)
        waitPrevious = world.makePlain("wait previous", 0)
        isListed = world.makePlain("is listed", 0)
        blockedOn = world.makePlain("blocked on", 0)
        lendsTo = world.makePlain("lends to", 0)
        firstLender = world.makePlain("first lender", 0)
        lenderNext = world.makePlain("lender next", 0)
        lenderPrevious = world.makePlain("lender previous", 0)
        timer = TimerNode(world)
    }
}

/// What code that switches threads needs beside `World`.
public protocol ExecWorld: World {
    /// The words of a thread that the caller knows to be there.
    subscript(thread: ThreadRef) -> ThreadCore<Self> { borrow }
    subscript(timer: TimerRef) -> TimerNode<Self> { borrow }
    /// Of each CPU up to `cpuCount`.
    subscript(cpu cpu: Int) -> CpuExec<Self> { borrow }
    /// Our numbers are below it. It grows as CPUs are started.
    var cpuCount: Int { get }

    /// As `withLock`, and then `next` with the lock released and interrupts still masked.
    func withLock<C: Context & ~Copyable, R>(
        _ lock: borrowing Lock, _ context: inout C, thenMasked next: (R, inout Masked) -> Void,
        _ body: (inout Spinning) -> R) -> R

    /// The thread that this CPU runs. Before `switchTo` returns it is still the one that is left.
    func currentThread() -> ThreadRef
    /// Makes `next` the current thread, and returns, once the caller runs again, the thread
    /// that was left for it. The caller has set `next`'s `onCpu`.
    func switchTo(_ next: ThreadRef, _ context: inout Masked) -> ThreadRef

    /// The counter, and this CPU's timer. Nil turns it off.
    func now() -> UInt64
    func setTimer(at: UInt64?)
    /// Turns interrupts on and waits for one, as one step, and returns with them masked.
    func idleWait(_ context: inout Masked)
    /// For random preemption: nil when that is off.
    func random() -> UInt64?
    /// The thread that was left has ended, and nothing uses its stack any more.
    func exited(_ thread: ThreadRef, _ context: inout Masked)
    /// Calls what a timer that is no thread's is there to call. No lock is held.
    func fire(_ timer: TimerRef, _ context: inout InInterrupt)
    /// Whether the running thread has a program. Others have no attention to pay.
    func hasProgram() -> Bool
    /// Asks the layer above what the early end of a wait means, for the running thread, which
    /// has a program. No lock is held.
    func lookAtAttention(_ context: inout Sleepable) -> Look
    /// Whether the running thread holds a lock that sleeps, or what is ordered with them.
    func holdsSleepLocks() -> Bool
    /// There is one in the whole kernel.
    var lending: Lending<Self> { borrow }
}

/// What each CPU has for its threads.
public struct CpuExec<W: ExecWorld>: ~Copyable {
    public let queue: RunQueue<W>
    public let timers: TimerHeap<W>
    /// Only this CPU writes it: 1 when it should look for a better thread.
    public let needsReschedule: W.Word
    /// Its idle thread, which is in no queue.
    public let idleThread: W.Word
    /// 1 from when it is first idle: it may be given threads.
    public let isScheduling: W.Word
    /// 1 while it runs its idle thread.
    public let isIdle: W.Word

    public init(_ world: W) {
        queue = RunQueue(world)
        timers = TimerHeap(world)
        needsReschedule = world.makeWord("needs reschedule", 0)
        idleThread = world.makeWord("idle thread", 0)
        isScheduling = world.makeWord("is scheduling", 0)
        isIdle = world.makeWord("is idle", 0)
    }
}
