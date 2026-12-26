// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import CFoundation
import KernelFoundation
import Maps
import Synchronization

// The kernel's address space (docs/lld/address-spaces.md). What is done with one is in
// ProgramSpace.swift, Fault.swift, ForkSpace.swift and Hold.swift, against any world.

/// A program's memory: its map and its page tables. A process has a `Use` of it, and so does
/// whoever looks into another's.
public struct AddressSpace: ~Copyable, Used, ProgramSpace {
    public typealias World = KernelWorld

    public let references = RefCount()
    public let uses = UseCount()
    private let lock: SharedLock<ProgramMap<KernelWorld>>
    private let root: Ref<SpaceRoot>

    private init(_ root: consuming Ref<SpaceRoot>, _ map: consuming ProgramMap<KernelWorld>) {
        lock = SharedLock(map, reason: "space map", order: .spaceMap)
        self.root = root
    }

    public var world: KernelWorld { KernelWorld() }
    public var tables: SpaceRef { root.space }
    /// For `UserSide.root` and `switchSpace`. It stays as long as the space.
    public var userRoot: UInt64 { root.userRoot }
    /// No CPU has its tables loaded.
    public var isUnused: Bool { KernelWorld()[space: tables].user.isUnused }

    /// The page after the last that a program may have: the end of its half.
    public static var endPage: UInt64 {
        let layout = KernelSpace.walker.layout
        let slots = layout.kernelRootSlots.isEmpty ? 512 : layout.kernelRootSlots.lowerBound
        return UInt64(slots) << (9 * UInt64(layout.topLevel))
    }

    /// An empty space. `ENOMEM`.
    public static func make(_ layout: MapLayout, _ limits: MapLimits = MapLimits()) throws(Errno) -> Use<AddressSpace> {
        precondition(layout.first > 0 && layout.end <= endPage, "a map beyond the program's half")
        let root = try SpaceRoot.make()
        guard let space = Ref(AddressSpace(root, ProgramMap(KernelWorld(), layout, limits))) else { throw .ENOMEM }
        return Use(new: space)
    }

    /// A child's space, by the entries' inheritance (Fork). `ENOMEM`.
    public borrowing func fork(_ context: inout Sleepable) throws(Errno) -> Use<AddressSpace> {
        let root = try SpaceRoot.make()
        let map = try forkMap(&context)
        // Without memory the map is dropped, and its entries' uses with it.
        guard let space = Ref(AddressSpace(root, map)) else { throw .ENOMEM }
        return Use(new: space)
    }

    public borrowing func withShared<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (borrowing ProgramMap<KernelWorld>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        try lock.withShared(&context, body)
    }

    public borrowing func withExclusive<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout ProgramMap<KernelWorld>, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        try lock.withExclusive(&context, body)
    }

    public static func giveBackLast(_ object: consuming Ref<AddressSpace>, _ context: inout Sleepable) {
        // Under the tables' lock, since nobody adds a use from 0 and any lock will do.
        let isLast = KernelWorld()[space: object.object.tables].withLock(&context) { _, spinning in
            object.object.uses.giveBack(&spinning)
        }
        if isLast { object.object.endAll(&context) }
    }

    /// Where the running thread's space is, which its program's use keeps. 0 when it has none.
    static func runningAddress() -> UInt {
        let world = KernelWorld()
        // Sound: the running thread's own.
        return unsafe UInt(world.thread(world.currentThread()).pointee.user.space.load(ordering: .relaxed))
    }

    /// The pages of `range` of the running thread's space, faulted in and held, as many as
    /// can be and at most 16 (docs/lld/syscall-path.md, Memory of the program).
    public borrowing func hold(
        _ range: UserRange, _ wanted: PageFault.Wanted, _ context: inout Sleepable
    ) -> HeldPages<KernelWorld> {
        checkRunning()
        return hold(UInt64(range.start), count: range.count, wanted, grows: true, &context)
    }

    /// The same for who may not name the CPU's accesses. `isWritten`: the pages are to be
    /// written, as for a `read` of a file.
    public borrowing func hold(
        _ range: UserRange, isWritten: Bool, _ context: inout Sleepable
    ) -> HeldPages<KernelWorld> {
        hold(range, isWritten ? .write : .read, &context)
    }
}

extension AddressSpace {
    /// The running thread runs its program in `space` from now on. The caller has a use of it,
    /// in the thread's `Caller`, until the thread has left it by `leaveProgramMemory`.
    public static func enter(_ space: borrowing Use<AddressSpace>) {
        // Sound: the space, with its root, stays for as long as the thread has the use.
        unsafe setOwnProgramRoot(space.object.userRoot, space: UInt64(space.objectAddress))
    }
}

/// Serves a fault of the running thread's program, its own or the kernel's in a copy. It may
/// sleep, and nothing is held that a fault may need. Nil when the access can be done now.
public func resolveFault(_ fault: PageFault, _ context: inout Sleepable) -> FaultRefusal? {
    precondition(!isUserAccessOpen() && !interrupts_masked() && heldLocks().allowsProgramMemory,
                 "a fault where it cannot sleep")
    // Sound: the space of the running thread, whose program has a use of it.
    guard let space = unsafe UnsafePointer<AddressSpace>(bitPattern: AddressSpace.runningAddress()) else { return .notMapped }
    do throws(FaultRefusal) {
        // Sound: the same.
        try unsafe space.pointee.fault(fault.address >> 12, fault.wanted, holding: false, grows: true, &context)
    } catch {
        return error
    }
    return nil
}

extension HeldPages where W == KernelWorld {
    /// The held bytes, for the `read` or `write` of a file. No page fault happens through it.
    @_lifetime(borrow self)
    public borrowing func mover() -> DataMover {
        var mover = DataMover(holder: self)
        var left = count
        var start = offset
        for index in 0..<pages {
            let size = min(4096 - start, left)
            // Sound: a page of RAM, which the hold keeps as long as the mover lives.
            unsafe mover.add(UInt(frameTable.virtual(frameTable.address(frame(index)))) + UInt(start), count: size)
            left -= size
            start = 0
        }
        return mover
    }
}

// MARK: No memory

/// What L5 does when a fault has waited three times 10 s for memory, as stock's
/// `vm_pageout_oom` does: of the processes that are not the system's, not protected and not
/// ending already, it kills the one with the most resident and swapped pages, and logs
/// stock's message, "was killed: a thread waited too long to allocate a page".
public struct OutOfMemory: Sendable {
    public let killLargest: @convention(thin) (inout Sleepable) -> Void
    public init(_ killLargest: @convention(thin) (inout Sleepable) -> Void) { self.killLargest = killLargest }
}

private let outOfMemory = Late<OutOfMemory>()

/// Once. Until then a fault waits for ever.
public func startOutOfMemory(_ handler: OutOfMemory) throws(Errno) {
    try outOfMemory.start(handler)
}

/// How long one wait lasts, in seconds' parts, and after how many L5 is asked.
private var waitsPerSecond: UInt64 { 100 }
private var waitsBeforeKill: UInt64 { 30 * waitsPerSecond }

extension KernelWorld: FaultWorld {
    public func forgetFetchable(_ frame: UInt32) { frameTable.setFetchable(frame, false) }

    public func write(_ bytes: RawSpan, toFrame frame: UInt32, at offset: Int) {
        precondition(offset >= 0 && offset + bytes.byteCount <= 4096, "a write beyond a frame")
        withBytes(ofFrame: frame) { into in
            into.withUnsafeMutableBytes { to in
                bytes.withUnsafeBytes { from in
                    if from.count == 0 { return }
                    // Sound: the frame has that many bytes from there, which was asked above.
                    unsafe (to.baseAddress! + offset).copyMemory(from: from.baseAddress!, byteCount: from.count)
                }
            }
        }
    }

    public func waitForMemory(_ waits: inout UInt64, _ context: inout Sleepable) -> Bool {
        // A process that ends does not wait: its memory is about to be free.
        if Exec(self).ownAttention().contains(.end) { return false }
        // Nothing says when memory comes free, so this looks again soon.
        sleepThread(until: platform.value.now() &+ platform.value.frequency / waitsPerSecond, &context)
        waits &+= 1
        if waits == waitsBeforeKill {
            waits = 0
            log("a fault has waited 30 s for memory")
            if outOfMemory.isStarted { outOfMemory.value.killLargest(&context) }
        }
        return true
    }
}
#endif
