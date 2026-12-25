// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Synchronization

/// The root of a program's page tables, and the CPUs that may have cached something of them
/// (docs/lld/address-spaces.md, The page tables). `UserSide.root` has its address. It stays
/// where it is until no thread has it and no CPU uses it.
public struct UserRoot: ~Copyable {
    public let address: Address<Physical>
    private let cpus = InlineArray<4, Atomic<UInt64>> { _ in Atomic(0) }

    public init(_ address: Address<Physical>) { self.address = address }

    /// For who has changed the tables, and has a fence before this.
    public var users: CpuSet {
        var words = InlineArray<4, UInt64>(repeating: 0)
        for index in 0..<4 { words[index] = cpus[index].load(ordering: .relaxed) }
        return CpuSet(words: words)
    }

    /// Before this CPU loads the root. Then it either sees a changed entry, or who changed it
    /// sees the bit: both sides have a fence between their two steps. QEMU does not check it.
    fileprivate borrowing func add(_ cpu: Int) {
        cpus[cpu >> 6].bitwiseOr(1 << UInt64(cpu & 63), ordering: .sequentiallyConsistent)
        atomicMemoryFence(ordering: .sequentiallyConsistent)
    }

    /// After this CPU has loaded another root and dropped what it had of this one. Releasing:
    /// whoever finds the set empty may free the tables.
    fileprivate borrowing func remove(_ cpu: Int) {
        cpus[cpu >> 6].bitwiseAnd(~(1 << UInt64(cpu & 63)), ordering: .releasing)
    }
}

#if hasFeature(Embedded)
/// This CPU leaves one program's memory for another's. Both are addresses of a `UserRoot`, or
/// 0 for the kernel's root alone, on which the kernel's own threads run.
public func switchSpace(from old: UInt64, to new: UInt64, _ context: inout Masked) {
    if old == new { return }
    let cpu = KernelWorld().cpu(&context)
    if new == 0 {
        loadKernelRoot(KernelSpace.walker.root)
    } else {
        // Sound: the space of a thread that runs or is about to, which keeps it.
        let root = unsafe UnsafePointer<UserRoot>(bitPattern: UInt(new))!
        // Sound: the same.
        unsafe root.pointee.add(cpu)
        // Sound: the same.
        loadUserRoot(unsafe root.pointee.address)
    }
    if old != 0 {
        // Sound: this CPU's bit is still in it, and nobody frees it before that is gone.
        unsafe UnsafePointer<UserRoot>(bitPattern: UInt(old))!.pointee.remove(cpu)
    }
}
#endif
