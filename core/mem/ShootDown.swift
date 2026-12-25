// SPDX-License-Identifier: BSD-2-Clause
import Arch
#if hasFeature(Embedded)
import ArchC
import CFoundation
#endif
import KernelFoundation

/// What the protocol keeps for each CPU.
public struct ShootDownCpu<W: World>: ~Copyable {
    /// The request: written by this CPU only, and read by those whose `pending` it is in.
    let start: W.Plain
    let pages: W.Plain
    /// The root of the program whose pages they are, or 0 for the kernel's.
    let root: W.Plain
    /// How many of them have yet to answer.
    let remaining: W.Word
    /// The CPUs that ask something of this one.
    let pending: InlineArray<4, W.Word>

    init(_ world: W) {
        start = world.makePlain("request start", 0)
        pages = world.makePlain("request pages", 0)
        root = world.makePlain("request root", 0)
        remaining = world.makeWord("remaining", 0)
        pending = InlineArray { _ in world.makeWord("pending", 0) }
    }
}

/// Makes every CPU forget mappings that were removed or restricted (docs/lld/kernel-memory.md,
/// Shoot-down). The order of its steps is what makes it right.
@safe public struct ShootDown<W: MemoryWorld>: ~Copyable {
    /// Above this many pages a CPU forgets everything.
    private static var pageByPageLimit: Int { 32 }

    private let world: W
    private let states: UnsafeMutablePointer<ShootDownCpu<W>>
    private let count: Int
    /// The CPUs that are on.
    private let on: InlineArray<4, W.Word>
    /// Not 0 while the others are stopped, by a panic or the debugger.
    private let alone: W.Word
    /// A second in the units of `clock`, after which a wait is reported.
    private let second: UInt64
    private let clock: @convention(thin) () -> UInt64

    /// `states` is memory for `count` CPUs, not initialised, that stays for as long as this.
    @unsafe public init(_ world: W, states: UnsafeMutablePointer<ShootDownCpu<W>>, count: Int,
                        second: UInt64, clock: @convention(thin) () -> UInt64) {
        precondition(count <= CpuSet.capacity)
        for cpu in 0..<count {
            // Sound: the caller's memory, for this element.
            unsafe (states + cpu).initialize(to: ShootDownCpu(world))
        }
        self.world = world
        unsafe self.states = states
        self.count = count
        on = InlineArray { _ in world.makeWord("cpus on", 0) }
        alone = world.makeWord("alone", 0)
        self.second = second
        self.clock = clock
    }

    /// While `alone`, `shootDown` works on this CPU only: the others are stopped and do not
    /// answer. Each drops all that it has cached before it goes on.
    public func setAlone(_ isAlone: Bool) {
        // Relaxed: the stop and the going on order it.
        alone.store(isAlone ? 1 : 0, .relaxed)
    }

    public var isAlone: Bool { alone.load(.relaxed) != 0 }

    public var cpusOn: CpuSet {
        var words = InlineArray<4, UInt64>(repeating: 0)
        // Relaxed: who must not miss a CPU has a fence before this.
        for index in 0..<4 { words[index] = on[index].load(.relaxed) }
        return CpuSet(words: words)
    }

    /// What a CPU does that starts, once its interrupt controller works, and before it turns
    /// interrupts on. Between the two it waits for nobody.
    public func join<C: StaysPut & ~Copyable>(_ context: inout C) {
        let cpu = world.cpu(&context)
        precondition(cpu < count)
        _ = on[cpu >> 6].or(1 << UInt64(cpu & 63), .sequentiallyConsistent)
        // Pairs with the fence in `shootDown`: who changed a table either sees the bit and
        // asks, or changed it before the flush below. QEMU does not check this.
        world.fence()
        world.invalidateHere()
        // An interrupt that was sent before the controller worked is made up for.
        answer(&context)
    }

    /// The other side: in the handler of the interrupt between CPUs.
    public func answer<C: StaysPut & ~Copyable>(_ context: inout C) {
        let cpu = world.cpu(&context)
        precondition(cpu < count)
        for index in 0..<4 {
            // Acquiring: pairs with the releasing `or` in `ask`, so the requests are read whole.
            // Sound: a state for each CPU below `count`, which `init` made.
            var asking = unsafe states[cpu].pending[index].exchange(0, .acquiring)
            while asking != 0 {
                let from = index * 64 + asking.trailingZeroBitCount
                asking &= asking - 1
                // Sound: a bit is only set for a CPU that has a state.
                let start = unsafe states[from].start.load()
                // Sound: the same.
                let pages = unsafe Int(states[from].pages.load())
                // Sound: the same.
                let root = unsafe states[from].root.load()
                if root == 0 {
                    invalidate(PageRange(start: Address(start), pages: pages))
                } else if world.hasUserRoot(root) {
                    // A CPU that has gone on to another root dropped these when it did.
                    invalidateUser(start, pages)
                }
                // Releasing: pairs with the initiator's wait, which may reuse the memory. The
                // request is not touched after this.
                _ = unsafe states[from].remaining.subtract(1, .releasing)
            }
        }
    }

    /// Returns when no CPU uses what the entries of `range` said before they were changed.
    /// The caller holds no spin lock and, when other CPUs are on, has interrupts on.
    public func shootDown(_ range: PageRange, _ context: inout Sleepable) {
        // The request is the CPU's: another thread here must not use it before the end.
        world.pinned(&context) { pinned in
            let cpu = world.cpu(&pinned)
            // After the entries were written, before the set is read. Pairs with the fence in
            // `join`, and with the table walkers of the other CPUs. QEMU does not check this.
            world.fence()
            var others = cpusOn
            others.remove(UInt32(cpu))
            if isAlone { others = CpuSet() }
            switch world.remoteInvalidation {
            case .direct:
                if !others.isEmpty { world.invalidateOthers(range, others) }
                invalidate(range)
            case .interrupts:
                ask(others, from: cpu, range.start.rawValue, range.pages, root: 0)
                invalidate(range)
                wait(others, from: cpu)
            }
        }
    }

    /// The same for `pages` pages of a program from the address `start`, with the CPUs of its
    /// space in place of all (docs/lld/address-spaces.md, The page tables).
    public func shootDown(_ start: UInt64, pages: Int, of space: borrowing UserRoot<W>, _ context: inout Sleepable) {
        world.pinned(&context) { pinned in
            let cpu = world.cpu(&pinned)
            // After the entries were written, before the set is read. Pairs with the fence in
            // `UserRoot`'s way in. QEMU does not check this.
            world.fence()
            var others = space.users
            let isHere = others.contains(UInt32(cpu))
            others.remove(UInt32(cpu))
            if isAlone { others = CpuSet() }
            switch world.remoteInvalidation {
            case .direct:
                if !others.isEmpty {
                    world.invalidateUserOthers(start, pages: pages > Self.pageByPageLimit ? 0 : pages, others)
                }
                if isHere { invalidateUser(start, pages) }
            case .interrupts:
                ask(others, from: cpu, start, pages, root: space.address.rawValue)
                if isHere { invalidateUser(start, pages) }
                wait(others, from: cpu)
            }
        }
    }

    private func ask(_ others: CpuSet, from cpu: Int, _ start: UInt64, _ pages: Int, root: UInt64) {
        // Sound: a state for each CPU below `count`, which `init` made.
        unsafe states[cpu].start.store(start)
        // Sound: a state for each CPU below `count`, which `init` made.
        unsafe states[cpu].pages.store(UInt64(pages))
        // Sound: a state for each CPU below `count`, which `init` made.
        unsafe states[cpu].root.store(root)
        // Relaxed: the releasing `or` below shows it.
        // Sound: a state for each CPU below `count`, which `init` made.
        unsafe states[cpu].remaining.store(UInt64(others.count), .relaxed)
        let word = cpu >> 6, bit: UInt64 = 1 << UInt64(cpu & 63)
        for other in 0..<count where others.contains(UInt32(other)) {
            // Releasing: pairs with the exchange in `answer`. The request is written first,
            // and the interrupt is sent after.
            // Sound: a state for each CPU below `count`, which `init` made.
            if unsafe states[other].pending[word].or(bit, .releasing) == 0 { world.interrupt(other, .shootDown) }
        }
    }

    private func wait(_ others: CpuSet, from cpu: Int) {
        if others.isEmpty { return }
        var since = clock()
        // Acquiring, which `wait` is: pairs with `answer`'s subtraction.
        // Sound: a state for each CPU below `count`, which `init` made.
        unsafe world.wait(states[cpu].remaining) { remaining in
            if remaining != 0, clock() &- since > second {
                since = clock()
                report(others, from: cpu, remaining)
            }
            return remaining == 0
        }
    }

    private func report(_ others: CpuSet, from cpu: Int, _ remaining: UInt64) {
        log("shoot-down: CPU \(cpu) has waited a second, and \(remaining) CPUs have not answered")
        for other in 0..<count where others.contains(UInt32(other)) {
            // Sound: a state for each CPU below `count`, which `init` made.
            if unsafe states[other].pending[cpu >> 6].load(.relaxed) & 1 << UInt64(cpu & 63) != 0 {
                log("  CPU \(other) has not taken the request")
            }
        }
    }

    private func invalidateUser(_ start: UInt64, _ pages: Int) {
        world.invalidateUserHere(start, pages: pages > Self.pageByPageLimit ? 0 : pages)
    }

    private func invalidate(_ range: PageRange) {
        if range.pages > Self.pageByPageLimit { world.invalidateHere() } else { world.invalidateHere(range) }
    }
}

#if hasFeature(Embedded)
private let kernel = Late<ShootDown<KernelWorld>>()

/// The pages that `startShootDown` needs.
var shootDownStatePages: Int { (MemoryLayout<ShootDownCpu<KernelWorld>>.stride * CpuSet.capacity + 4095) / 4096 }

/// Once, on CPU 0, with `shootDownStatePages` pages that are its own.
@unsafe func startShootDown(in memory: UnsafeMutableRawPointer) {
    do throws(Errno) {
        // Sound: the caller's pages.
        try kernel.start(unsafe ShootDown(
            KernelWorld(), states: memory.bindMemory(to: ShootDownCpu<KernelWorld>.self, capacity: CpuSet.capacity),
            count: CpuSet.capacity, second: roughCounterFrequency, clock: { cpu_counter() }))
    } catch {
        panic("no memory for the shoot-down")
    }
}

/// Adds this CPU to those that are on: `ShootDown.join`, and on riscv64 to those that
/// `publish` fences.
public func joinShootDowns<C: StaysPut & ~Copyable>(_ context: inout C) {
    fenceThisCpuOnPublish(&context)
    kernel.value.join(&context)
}

/// Forgets on every CPU what `range` mapped, after its entries were cleared.
public func shootDown(_ range: PageRange, _ context: inout Sleepable) {
    #if KANE_DEBUG
    // Two CPUs that wait with interrupts off would wait for each other.
    precondition(kernel.value.isAlone || kernel.value.cpusOn.count < 2 || !interrupts_masked())
    #endif
    kernel.value.shootDown(range, &context)
}

/// Before the CPUs are stopped, and after. Nothing is done before the shoot-down starts.
func setShootDownsAlone(_ isAlone: Bool) {
    if kernel.isStarted { kernel.value.setAlone(isAlone) }
}

/// The same for a program's pages, on the CPUs that use its root.
func shootDown(_ start: UInt64, pages: Int, of space: borrowing UserRoot<KernelWorld>, _ context: inout Sleepable) {
    #if KANE_DEBUG
    precondition(kernel.value.isAlone || kernel.value.cpusOn.count < 2 || !interrupts_masked())
    #endif
    kernel.value.shootDown(start, pages: pages, of: space, &context)
}

func answerShootDowns(_ context: inout InInterrupt) {
    kernel.value.answer(&context)
}
#endif
