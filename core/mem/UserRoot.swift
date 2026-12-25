// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation

/// The root of a program's page tables, and the CPUs that may have cached something of them
/// (docs/lld/address-spaces.md, The page tables). `UserSide.root` has its address. It stays
/// where it is until no thread has it and no CPU uses it.
public struct UserRoot<W: World>: ~Copyable, @unchecked Sendable {
    public let address: Address<Physical>
    private let cpus: InlineArray<4, W.Word>

    public init(_ address: Address<Physical>, _ world: W) {
        self.address = address
        cpus = InlineArray { _ in world.makeWord("space cpus", 0) }
    }

    /// For who has changed the tables, and has a fence before this.
    public var users: CpuSet {
        var words = InlineArray<4, UInt64>(repeating: 0)
        for index in 0..<4 { words[index] = cpus[index].load(.relaxed) }
        return CpuSet(words: words)
    }

    /// No CPU has it. For who frees the tables: acquiring, which pairs with `remove`, so what
    /// those CPUs walked is done with.
    public var isUnused: Bool {
        var any: UInt64 = 0
        for index in 0..<4 { any |= cpus[index].load(.acquiring) }
        return any == 0
    }

    /// Before this CPU loads the root. Then it either sees a changed entry, or who changed it
    /// sees the bit: both sides have a fence between their two steps. QEMU does not check it.
    private borrowing func add(_ cpu: Int, _ world: W) {
        _ = cpus[cpu >> 6].or(1 << UInt64(cpu & 63), .sequentiallyConsistent)
        world.fence()
    }

    /// After this CPU has loaded another root and dropped what it had of this one. Releasing:
    /// pairs with `isUnused`.
    private borrowing func remove(_ cpu: Int) {
        _ = cpus[cpu >> 6].and(~(1 << UInt64(cpu & 63)), .releasing)
    }
}

// The three ways in which a CPU goes from one root to another. The order of their steps is
// what `UserRoot` promises, and the checker runs them.
extension UserRoot where W: SpaceWorld {
    /// From the kernel's root to this one.
    public borrowing func enter(_ cpu: Int, _ world: W) {
        add(cpu, world)
        world.loadUserRoot(address)
    }

    /// From another program's root, `old`, to this one.
    public borrowing func take(_ cpu: Int, from old: borrowing UserRoot, _ world: W) {
        enter(cpu, world)
        old.remove(cpu)
    }

    /// From this one to the kernel's.
    public borrowing func leave(_ cpu: Int, _ world: W) {
        world.loadKernelRoot()
        remove(cpu)
    }
}

#if hasFeature(Embedded)
/// This CPU leaves one program's memory for another's. Both are addresses of a `UserRoot`, or
/// 0 for the kernel's root alone, on which the kernel's own threads run.
public func switchSpace(from old: UInt64, to new: UInt64, _ context: inout Masked) {
    if old == new { return }
    let world = KernelWorld()
    let cpu = world.cpu(&context)
    func root(_ address: UInt64) -> UnsafePointer<UserRoot<KernelWorld>> {
        // Sound: the space of a thread that runs or is about to, which keeps it.
        unsafe UnsafePointer<UserRoot<KernelWorld>>(bitPattern: UInt(address))!
    }
    if new == 0 {
        // Sound: as above, and this CPU's bit is still in it.
        unsafe root(old).pointee.leave(cpu, world)
    } else if old == 0 {
        // Sound: as above.
        unsafe root(new).pointee.enter(cpu, world)
    } else {
        // Sound: both, as above.
        unsafe root(new).pointee.take(cpu, from: root(old).pointee, world)
    }
}
#endif
