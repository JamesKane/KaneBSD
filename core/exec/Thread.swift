// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

/// Up to 19 bytes and a zero, as stock's.
public struct ThreadName: BitwiseCopyable, Sendable, ExpressibleByStringLiteral {
    public private(set) var bytes = InlineArray<20, UInt8>(repeating: 0)

    /// What does not fit is cut off.
    public init(_ name: StaticString) {
        for index in 0..<min(name.utf8CodeUnitCount, 19) {
            // Sound: a StaticString's pointer is to that many bytes.
            bytes[index] = unsafe name.utf8Start[index]
        }
    }

    public init(stringLiteral name: StaticString) { self.init(name) }

    /// `name` and a number, as in "idle 3".
    public init(_ name: StaticString, _ number: Int) {
        self.init(name)
        var at = min(name.utf8CodeUnitCount, 16)
        bytes[at] = 0x20
        var divisor = number >= 100 ? 100 : number >= 10 ? 10 : 1
        while divisor > 0, at < 18 {
            at += 1
            bytes[at] = UInt8(truncatingIfNeeded: 0x30 + number / divisor % 10)
            divisor /= 10
        }
    }
}

/// A thread's code, named by a type: `run` is called once, on the new thread.
public protocol ThreadBody {
    associatedtype Object: Counted & ~Copyable
    static func run(_ object: consuming Ref<Object>, _ context: inout Sleepable)
}

/// The CPUs that a thread may run on.
public enum Binding: Sendable { case any, cpu(Int) }

/// What a thread starts with: its body, and the address of the object's reference.
typealias ThreadEntry = @convention(thin) (UInt, inout Sleepable) -> Void

public struct Thread: ~Copyable, Counted {
    /// First: see `KernelWorld`'s timers.
    public let core: ThreadCore<KernelWorld>
    public let references = RefCount()
    /// As stock's: above 100000.
    public let id: Int32
    public let name: ThreadName
    /// The stack's end, or 0 once it is gone. The stack's top word has the saved stack pointer.
    public let stackTop: Atomic<UInt64>
    /// The list of all threads, guarded by its lock.
    let allNext = Atomic<UInt64>(0)
    let allPrevious = Atomic<UInt64>(0)
    let entry: ThreadEntry
    /// The reference that `entry` takes over. Written before the thread can run.
    let object = Atomic<UInt64>(0)
    let joining = SpinLock(Joining())
    /// The locks that sleep which it holds. Only the thread itself uses it.
    let held = Cell(HeldLocks())
    /// Of the program that it runs, if any.
    public let user = UserSide()

    init(id: Int32, name: ThreadName, stackTop: Address<KernelVirtual>, priority: UInt8, boundTo cpu: Int?,
         entry: ThreadEntry) {
        self.id = id
        self.name = name
        self.stackTop = Atomic(stackTop.rawValue)
        self.entry = entry
        core = ThreadCore(KernelWorld(), priority: priority, boundTo: cpu)
    }
}

/// The right to wait for a thread to end. Dropped, the thread goes on alone.
public struct ThreadHandle: ~Copyable {
    let reference: Ref<Thread>

    /// The thread, which is there as long as this is.
    public var thread: ThreadRef { ThreadRef(UInt64(reference.address)) }

    /// Returns once `run` has. A thread does not join itself.
    public consuming func join(_ context: inout Sleepable) {
        precondition(thread != KernelWorld().currentThread(), "a thread that joins itself")
        do throws(Errno) {
            let _: Bool = try reference.object.joining.wait(&context, reason: "join", deadline: nil) { joining, _ in
                joining.isDone ? true : nil
            }
        } catch {
            panic("a wait without a deadline timed out")
        }
    }
}

// MARK: The list of all threads

private struct AllThreads: ~Copyable {
    var count = 0
    /// Stock's ids start above the largest process id.
    var nextId: Int32 = 100_001
}

private let allThreads = Late<SpinLock<AllThreads>>()
/// The head of the list, written under its lock. Outside it, so that a debugger can read it
/// while a stopped CPU holds the lock.
private let firstThread = Atomic<UInt64>(0)

private func pointer(_ thread: UInt64) -> UnsafePointer<Thread> {
    // Sound: only of threads on the list, or that a caller of ours holds.
    unsafe UnsafePointer(bitPattern: UInt(thread))!
}

private func list<C: Context & ~Copyable>(_ thread: UInt64, _ context: inout C) {
    allThreads.value.withLock(&context) { all, _ in
        // Sound: a new thread, and those on the list, which the lock keeps there.
        let first = firstThread.load(ordering: .relaxed)
        // Sound: the same.
        unsafe pointer(thread).pointee.allNext.store(first, ordering: .relaxed)
        // Sound: and the first of the list.
        if first != 0 { unsafe pointer(first).pointee.allPrevious.store(thread, ordering: .relaxed) }
        // Releasing: a debugger that reads the head without the lock sees the thread's links.
        firstThread.store(thread, ordering: .releasing)
        all.count += 1
    }
}

func unlist<C: Context & ~Copyable>(_ thread: ThreadRef, _ context: inout C) {
    allThreads.value.withLock(&context) { all, _ in
        // Sound: the list's lock is held, and the list's reference is still counted.
        let next = unsafe pointer(thread.rawValue).pointee.allNext.load(ordering: .relaxed)
        // Sound: the same.
        let previous = unsafe pointer(thread.rawValue).pointee.allPrevious.load(ordering: .relaxed)
        // Sound: its neighbours on the list.
        if previous == 0 {
            firstThread.store(next, ordering: .relaxed)
        } else {
            unsafe pointer(previous).pointee.allNext.store(next, ordering: .relaxed)
        }
        // Sound: the same.
        if next != 0 { unsafe pointer(next).pointee.allPrevious.store(previous, ordering: .relaxed) }
        all.count -= 1
    }
}

/// How many threads there are, ended ones that the reaper has not finished with among them.
public func threadCount<C: Context & ~Copyable>(_ context: inout C) -> Int {
    allThreads.value.withLock(&context) { all, _ in all.count }
}

private func walk(from first: UInt64, _ body: (borrowing Thread) -> Void) {
    var thread = first
    while thread != 0 {
        // Sound: on the list, which holds a reference to it.
        unsafe body(pointer(thread).pointee)
        // Sound: the same.
        thread = unsafe pointer(thread).pointee.allNext.load(ordering: .relaxed)
    }
}

/// Every thread, under the list's lock: `body` takes no lock and allocates nothing but what
/// a console needs.
public func forEachThread<C: Context & ~Copyable>(_ context: inout C, _ body: (borrowing Thread) -> Void) {
    allThreads.value.withLock(&context) { _, _ in walk(from: firstThread.load(ordering: .relaxed), body) }
}

/// The same without the lock, for a debugger or a dump: only while every other CPU is
/// stopped, since one of them may hold it.
@unsafe public func forEachStoppedThread(_ body: (borrowing Thread) -> Void) {
    // Acquiring: pairs with `list`.
    walk(from: firstThread.load(ordering: .acquiring), body)
}

// MARK: Making threads

private struct Thick { let function: (UInt, inout Sleepable) -> Void }

/// The body's function without a context, so that the thread can store it and calls it
/// without counting references. A closure in generic code cannot be made `thin` in Swift.
private func thinEntry<B: ThreadBody>(_: B.Type) -> ThreadEntry {
    let thick = Thick(function: { address, context in
        // Sound: `spawn` leaked it for this one call.
        B.run(unsafe Ref<B.Object>(adopting: address), &context)
    })
    // Sound: a function value is its code and its context, here two words.
    let words = unsafe unsafeBitCast(thick, to: (UInt, UInt).self)
    precondition(words.1 == 0, "a thread's body that captures")
    // Sound: without a context, the code takes what a thin function of the type takes.
    return unsafe unsafeBitCast(words.0, to: ThreadEntry.self)
}

/// Where the first switch to a new thread arrives, on its stack, with interrupts masked.
private func threadArrives(_ left: UnsafeMutableRawPointer?, _ argument: UInt64) {
    withInterruptsMasked { masked in
        // Sound: only the address.
        Exec(KernelWorld()).finishSwitch(ThreadRef(UInt64(UInt(bitPattern: left))), &masked)
    }
    enableInterrupts()
    // Sound: this is where a thread begins.
    var context = unsafe Sleepable()
    // What was asked during the switch.
    Exec(KernelWorld()).preemptIfAsked(drawing: false)
    // Sound: the new thread, which is running.
    let thread = unsafe pointer(argument)
    // Sound: the same, and the running thread's reference keeps it.
    let entry = unsafe thread.pointee.entry
    // Sound: the same.
    let object = unsafe UInt(thread.pointee.object.load(ordering: .relaxed))
    entry(object, &context)
    // Sound: the same.
    unsafe exitThread(thread.pointee, context)
}

/// A new thread on a stack of its own, on the list and ready to be switched to, but in no
/// run queue. The two references of the running thread and of the list are counted.
private func makeThread(_ name: ThreadName, priority: UInt8, boundTo cpu: Int?, entry: ThreadEntry,
                        _ context: inout Sleepable) throws(Errno) -> Ref<Thread> {
    let stack = try Stack.make(&context)
    let top = stack.top
    let id = allThreads.value.withLock(&context) { all, _ in
        all.nextId += 1
        return all.nextId - 1
    }
    guard let thread = Ref(Thread(id: id, name: name, stackTop: top, priority: priority, boundTo: cpu, entry: entry)) else {
        stack.end(&context)
        throw .ENOMEM
    }
    _ = stack.leak()
    let address = UInt64(thread.address)
    // Sound: a new stack that nothing runs on, and an entry that does not return. The top is
    // kept for the frame of a program.
    let saved = unsafe thread_prepare(top.rawValue - userFrameReserve, threadArrives, address)
    // Sound: the top word of the new stack.
    unsafe savedStackPointer(top.rawValue).pointee = saved
    _ = thread.share().leak()
    _ = thread.share().leak()
    // Sound: a new stack's top, which this thread now has.
    unsafe setThreadStack(top: top.rawValue, isInUse: true)
    list(address, &context)
    return thread
}

/// How much of the running thread's stack is in use, down to the caller: for a test of how
/// deep a path goes.
@inline(never) public func stackBytesInUse() -> Int {
    var here: UInt64 = 0
    let address = withUnsafePointer(to: &here) { UInt64(UInt(bitPattern: $0)) }
    // A stack ends where its slot does.
    return Int(StackSlot.size - address % StackSlot.size)
}

/// Starts a thread that runs `B.run(object, context)`. `ENOMEM` when there is no memory for
/// it, and then `object` is dropped. `EINVAL` for a CPU that is not there, or is off.
public func spawn<B: ThreadBody>(
    _: B.Type, _ object: consuming Ref<B.Object>, _ name: ThreadName, priority: UInt8, on binding: Binding = .any,
    _ context: inout Sleepable
) throws(Errno) -> ThreadHandle {
    var bound: Int? = nil
    if case .cpu(let cpu) = binding {
        if !isCpuUsable(cpu) { throw .EINVAL }
        bound = cpu
    }
    let thread = try makeThread(name, priority: priority, boundTo: bound, entry: thinEntry(B.self), &context)
    thread.object.object.store(UInt64(object.leak()), ordering: .relaxed)
    start(thread, &context)
    return ThreadHandle(reference: thread)
}

/// A thread that is made and has not started, for `fork`: all that can fail comes before the
/// step that makes the child visible. It gets its object as it starts.
public struct PreparedThread<B: ThreadBody>: ~Copyable {
    fileprivate let thread: Ref<Thread>
    fileprivate init(_ thread: consuming Ref<Thread>) { self.thread = thread }

    /// Where it is, for whoever asks it to look before it runs.
    public var ref: ThreadRef { ThreadRef(UInt64(thread.address)) }
    /// `td_tid`.
    public var id: Int32 { thread.object.id }

    /// It runs `B.run(object, context)` from now on, and goes on alone.
    public consuming func start(_ object: consuming Ref<B.Object>, _ context: inout Sleepable) {
        thread.object.object.store(UInt64(object.leak()), ordering: .relaxed)
        startPrepared(thread, &context)
    }

    /// It never ran: its stack and record are given back.
    public consuming func discard(_ context: inout Sleepable) { releaseThread(ref, &context) }
}

/// `spawn` without the start. `ENOMEM`.
public func prepare<B: ThreadBody>(
    _: B.Type, _ name: ThreadName, priority: UInt8, _ context: inout Sleepable
) throws(Errno) -> PreparedThread<B> {
    PreparedThread(try makeThread(name, priority: priority, boundTo: nil, entry: thinEntry(B.self), &context))
}

private func start(_ thread: borrowing Ref<Thread>, _ context: inout Sleepable) {
    let ref = ThreadRef(UInt64(thread.address))
    // Any lock below the run queue's would do, for its token.
    thread.object.joining.withLock(&context) { _, spinning in
        Exec(KernelWorld()).makeReady(ref, &spinning)
    }
}

private func startPrepared(_ thread: borrowing Ref<Thread>, _ context: inout Sleepable) { start(thread, &context) }

// MARK: Before and after there are threads

private let running = Atomic<Bool>(false)

/// Whether the CPU this runs on schedules threads. Before the boot code is a thread, no.
public func threadsAreRunning() -> Bool {
    // Relaxed: CPU 0 sets it before there is another that schedules.
    running.load(ordering: .relaxed) && Int(cpuHint()) < KernelWorld().cpuCount
}

/// The name of the running thread, for a panic's message.
private func currentThreadName() -> InlineArray<20, UInt8> {
    let current = KernelWorld().currentThread()
    if current == .none { return InlineArray(repeating: 0) }
    // Sound: the current thread is there while it runs.
    return unsafe pointer(current.rawValue).pointee.name.bytes
}

func enableInterrupts() {
    #if arch(x86_64)
    interrupts_restore(0x200)
    #elseif arch(arm64)
    arm64_interrupts_on()
    #elseif arch(riscv64)
    interrupts_restore(2)
    #endif
}

private func idleBody(_: UInt, _: inout Sleepable) {
    Exec(KernelWorld()).idleLoop()
}

private struct Reaper: ThreadBody {
    struct Nothing: Counted, ~Copyable {
        let references = RefCount()
    }
    static func run(_ object: consuming Ref<Nothing>, _ context: inout Sleepable) { reap(0, &context) }
}

/// The thread that `cpu` runs when there is no other. It is in no run queue and never ends.
func makeIdleThread(for cpu: Int, _ context: inout Sleepable) throws(Errno) {
    let idle = try makeThread(ThreadName("idle", cpu), priority: 255, boundTo: cpu, entry: idleBody, &context)
    idle.object.core.lastCpu.store(CpuField.of(cpu), .relaxed)
    KernelWorld()[cpu: cpu].idleThread.store(UInt64(idle.address), .relaxed)
    _ = idle.leak()
}

/// Makes the boot code a thread, with CPU 0's run queue, idle thread and reaper, and turns
/// interrupts on. Once, after the allocator and `Platform` have started, with interrupts
/// masked.
public func startThreads(_ context: inout Sleepable) throws(Errno) {
    let world = KernelWorld()
    // The timers may have made CPU 0's already.
    if world.cpuCount == 0 { try addCpuExec() }
    // 100 ms, as stock's round-robin default.
    withInterruptsMasked { _ in world[cpu: 0].queue.sliceLength.store(platform.value.frequency / 10) }

    // A byte for each slot of stacks, which stays.
    let table = try Mapping.memory(pages: (threadStackSlots + 4095) / 4096, &context)
    // Sound: new memory of that size, zeroed here, and then arch's for good.
    let bytes = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(table.start.rawValue))!
    unsafe bytes.initialize(repeating: 0, count: threadStackSlots)
    unsafe setThreadStackTable(bytes)
    table.leak()

    try allThreads.start(SpinLock(AllThreads(), rank: .threadList))
    try graveyard.start(SpinLock(Graveyard()))
    try sleepers.start(SpinLock(Sleepers()))

    // The boot code, on the stack it has. It never ends.
    let top = boot_stack_high()
    let id = allThreads.value.withLock(&context) { all, _ in
        all.nextId += 1
        return all.nextId - 1
    }
    guard let boot = Ref(Thread(id: id, name: "swapper", stackTop: Address(top), priority: 120, boundTo: nil,
                                entry: idleBody)) else { throw .ENOMEM }
    let bootAddress = UInt64(boot.address)
    list(bootAddress, &context)
    withInterruptsMasked { masked in
        boot.object.core.state.store(ThreadState.running.rawValue, .relaxed)
        boot.object.core.onCpu.store(CpuField.of(0), .relaxed)
        boot.object.core.lastCpu.store(CpuField.of(0), .relaxed)
        // Sound: the thread that runs, which is never freed.
        unsafe setCurrentThread(UnsafeMutableRawPointer(bitPattern: UInt(bootAddress))!, stackTop: Address(top), &masked)
        world.withLock(world[cpu: 0].queue.lock, &masked) { _ in world[cpu: 0].queue.runningPriority.store(120) }
    }
    // The running thread's reference and the list's: the boot thread never gives them back.
    _ = boot.leak()
    setThreadNameSource(currentThreadName)
    // Relaxed: one CPU runs.
    running.store(true, ordering: .relaxed)

    try makeIdleThread(for: 0, &context)
    // From here on a trap of a program is one.
    try startUserTraps()

    guard let nothing = Ref(Reaper.Nothing()) else { throw .ENOMEM }
    let reaper = try spawn(Reaper.self, nothing, "reaper", priority: 88, &context)
    _ = consume reaper

    enableInterrupts()
}

// MARK: Random preemption

private let preemptSeed = Atomic<UInt64>(0)
private let preemptState = Atomic<UInt64>(0)

/// Random preemption from now on, or none with 0. For tests: `debug.kane.preempt_seed`.
public func setPreemptSeed(_ seed: UInt64) {
    preemptState.store(seed, ordering: .relaxed)
    preemptSeed.store(seed, ordering: .relaxed)
}

// MARK: The kernel's world

/// For each CPU, where its `CpuExec` is, or 0. Written before anything can name the CPU.
nonisolated(unsafe) private var cpuExecs = InlineArray<256, UInt64>(repeating: 0)
private let cpuCount = Atomic<Int>(0)

private let theLending = Late<Lending<KernelWorld>>()

/// Makes the next CPU's queue and timers. CPUs are added in the order of their numbers.
func addCpuExec() throws(Errno) {
    let cpu = cpuCount.load(ordering: .relaxed)
    guard cpu < CpuSet.capacity else { throw .ENOSPC }
    if cpu == 0 { try theLending.start(Lending(KernelWorld())) }
    let size = MemoryLayout<CpuExec<KernelWorld>>.size
    // Sound: new memory of that size, which is never freed.
    guard let memory = unsafe memory_allocate(size, MemoryLayout<CpuExec<KernelWorld>>.alignment) else { throw .ENOMEM }
    // Sound: the same.
    unsafe memory.bindMemory(to: CpuExec<KernelWorld>.self, capacity: 1).initialize(to: CpuExec(KernelWorld()))
    cpuExecs[cpu] = UInt64(UInt(bitPattern: memory))
    // Releasing: whoever sees the count sees what was made.
    cpuCount.store(cpu + 1, ordering: .releasing)
}

/// The word in which the switch keeps a thread's stack pointer.
private func savedStackPointer(_ stackTop: UInt64) -> UnsafeMutablePointer<UInt64> {
    // Sound: the top word of a thread's stack, which is there while the thread may run.
    unsafe UnsafeMutablePointer(bitPattern: UInt(stackTop) - 8)!
}

extension KernelWorld: ExecWorld {
    func thread(_ thread: ThreadRef) -> UnsafePointer<Thread> {
        // Sound: whoever has a ThreadRef knows that the thread is there.
        unsafe UnsafePointer(bitPattern: UInt(thread.rawValue))!
    }

    public subscript(thread: ThreadRef) -> ThreadCore<KernelWorld> {
        // Sound: as in `thread`.
        @_unsafeSelfDependentResult borrow { unsafe self.thread(thread).pointee.core }
    }

    public subscript(timer: TimerRef) -> TimerNode<KernelWorld> {
        @_unsafeSelfDependentResult borrow {
            // Sound: a thread's timer is the first of its fields, so it is where the thread is.
            // Any other is a node in memory of its own, which its `Timer` keeps.
            unsafe UnsafePointer<TimerNode<KernelWorld>>(bitPattern: UInt(timer.rawValue & ~1))!.pointee
        }
    }

    public subscript(cpu cpu: Int) -> CpuExec<KernelWorld> {
        // Sound: written before the CPU had a number, and it stays.
        @_unsafeSelfDependentResult borrow { unsafe UnsafePointer<CpuExec<KernelWorld>>(bitPattern: UInt(cpuExecs[cpu]))!.pointee }
    }

    public var cpuCount: Int { Core.cpuCount.load(ordering: .acquiring) }

    @inline(__always) public func withLock<C: Context & ~Copyable, R>(
        _ lock: borrowing Lock, _ context: inout C, thenMasked next: (R, inout Masked) -> Void,
        _ body: (inout Spinning) -> R) -> R {
        lock.lock.withLock(&context, thenMasked: { next($0, &$1) }) { _, spinning in body(&spinning) }
    }

    @inline(__always) public func currentThread() -> ThreadRef {
        // Sound: only the address.
        ThreadRef(UInt64(UInt(bitPattern: unsafe Arch.currentThread())))
    }

    public func switchTo(_ next: ThreadRef, _ context: inout Masked) -> ThreadRef {
        let current = currentThread()
        // Sound: both are threads that the caller holds, and whose stacks are there.
        let from = unsafe thread(current).pointee.stackTop.load(ordering: .relaxed)
        // Sound: the same.
        let to = unsafe thread(next).pointee.stackTop.load(ordering: .relaxed)
        // The programs' sides: the registers that the kernel does not use, and the memory.
        // Sound: the running thread's own.
        let saved = unsafe thread(current).pointee.user.registers.load(ordering: .relaxed)
        // Sound: a thread that runs nowhere, whose own writes its `onCpu` of none published.
        let restored = unsafe thread(next).pointee.user.registers.load(ordering: .relaxed)
        // Sound: the area of the thread that leaves this CPU, with interrupts masked.
        if saved != 0 { unsafe leaveUser(saved) }
        // Sound: the area of the thread that gets it, which nothing of the kernel changes.
        if restored != 0 { unsafe enterUser(restored) }
        // Sound: as the two above.
        switchSpace(from: unsafe thread(current).pointee.user.root.load(ordering: .relaxed),
                    to: unsafe thread(next).pointee.user.root.load(ordering: .relaxed), &context)
        // Sound: only stored.
        unsafe setCurrentThread(UnsafeMutableRawPointer(bitPattern: UInt(next.rawValue))!, stackTop: Address(to), &context)
        // Sound: `next` runs nowhere: its `onCpu` was none, read acquiring, or this CPU's. So
        // its stack pointer is saved. Interrupts are masked.
        let left = unsafe context_switch(savedStackPointer(from), savedStackPointer(to).pointee,
                                         UnsafeMutableRawPointer(bitPattern: UInt(current.rawValue)))
        return ThreadRef(UInt64(UInt(bitPattern: left)))
    }

    public func now() -> UInt64 { platform.value.now() }
    public func setTimer(at: UInt64?) { platform.value.setTimer(at: at) }
    public func idleWait(_ context: inout Masked) { cpu_idle_wait() }

    public func random() -> UInt64? {
        // Relaxed: any value will do.
        if preemptSeed.load(ordering: .relaxed) == 0 { return nil }
        // splitmix64.
        var value = preemptState.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).newValue
        value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
        value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
        return value ^ value >> 31
    }

    public func fire(_ timer: TimerRef, _ context: inout InInterrupt) { fireKernelTimer(timer, &context) }
    public var lending: Lending<KernelWorld> { @_unsafeSelfDependentResult borrow { theLending.value } }
    public func exited(_ thread: ThreadRef, _ context: inout Masked) { bury(thread, &context) }
    public func hasProgram() -> Bool { Core.hasProgram() }
    public func lookAtAttention(_ context: inout Sleepable) -> Look { Core.lookAtAttention(&context) }
    public func holdsSleepLocks() -> Bool { !heldLocks().isEmpty }
}
