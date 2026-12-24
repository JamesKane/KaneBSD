// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

/// Up to 19 bytes and a zero, as stock's.
public struct ThreadName: BitwiseCopyable, Sendable {
    public private(set) var bytes = InlineArray<20, UInt8>(repeating: 0)

    /// What does not fit is cut off.
    public init(_ name: StaticString) {
        for index in 0..<min(name.utf8CodeUnitCount, 19) {
            // Sound: a StaticString's pointer is to that many bytes.
            bytes[index] = unsafe name.utf8Start[index]
        }
    }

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

    public init(id: Int32, name: ThreadName, stackTop: Address<KernelVirtual>, priority: UInt8, boundTo cpu: Int? = nil) {
        self.id = id
        self.name = name
        self.stackTop = Atomic(stackTop.rawValue)
        core = ThreadCore(KernelWorld(), priority: priority, boundTo: cpu)
    }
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
    public func random() -> UInt64? { nil }
    public func fire(_ timer: TimerRef, _ context: inout InInterrupt) { fireKernelTimer(timer, &context) }
    public var lending: Lending<KernelWorld> { @_unsafeSelfDependentResult borrow { theLending.value } }
    public func exited(_ thread: ThreadRef, _ context: inout Masked) { panic("no thread ends yet") }
}
