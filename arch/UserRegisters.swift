// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// The registers that the kernel does not use, and their area (docs/lld/syscall-path.md,
// Registers that the kernel does not use). amd64: x87, SSE and AVX by XSAVE, %fs.base,
// %gs.base and the selectors. arm64: FP and SIMD, and TPIDR_EL0. riscv64: the D registers;
// tp is in the frame.

/// The size of an area, which the first CPU sets to what it can do.
let userRegistersBytes = Atomic<Int>(0)

/// Where `user.S` of amd64 has XSAVE's part, after the bases and selectors.
private var stateOffset: Int { 64 }

/// The registers of a thread while it is not on a CPU.
@frozen public struct UserRegisters: ~Copyable {
    private let address: UInt

    private static var alignment: Int { 64 }

    public static var size: Int { userRegistersBytes.load(ordering: .relaxed) }

    /// With what a new program starts with. `ENOMEM`.
    public init() throws(Errno) {
        precondition(Self.size != 0, "no CPU has been set up for programs")
        // Sound: a size and a power of two.
        guard let memory = unsafe memory_allocate(Self.size, Self.alignment) else { throw .ENOMEM }
        // Sound: only the address.
        address = UInt(bitPattern: memory)
        reset()
    }

    /// Takes over what `leak` gave up.
    @unsafe public init(adopting address: UInt64) { self.address = UInt(address) }

    public consuming func leak() -> UInt64 {
        let kept = address
        discard self
        return UInt64(kept)
    }

    deinit {
        // Sound: from `memory_allocate` in `init`, with this size.
        unsafe memory_free(UnsafeMutableRawPointer(bitPattern: address)!, Self.size, Self.alignment)
    }

    /// What `execve` and a new thread start with.
    public mutating func reset() {
        // Sound: this area, of that size.
        let area = unsafe UnsafeMutableRawPointer(bitPattern: address)!
        // Sound: inside it.
        unsafe area.initializeMemory(as: UInt8.self, repeating: 0, count: Self.size)
        #if arch(x86_64)
        // Stock's selectors of a 64-bit program.
        for (offset, selector): (Int, UInt16) in [(16, 0x3b), (18, 0x3b), (20, 0x13), (22, 0x1b)]
            as InlineArray<4, (Int, UInt16)> {
            // Sound: inside the area.
            unsafe area.storeBytes(of: selector, toByteOffset: offset, as: UInt16.self)
        }
        // XRSTOR takes MXCSR from the area whatever XSTATE_BV says, and FXRSTOR all of it. So
        // the control words are stock's, not zeros, which would unmask every exception.
        // Sound: inside the area.
        unsafe area.storeBytes(of: 0x37f, toByteOffset: stateOffset, as: UInt16.self)
        // Sound: the same.
        unsafe area.storeBytes(of: 0x1f80, toByteOffset: stateOffset + 24, as: UInt32.self)
        #endif
    }

    public mutating func copy(from other: borrowing UserRegisters) {
        // Sound: two areas of one size.
        unsafe UnsafeMutableRawPointer(bitPattern: address)!.copyMemory(
            from: UnsafeRawPointer(bitPattern: other.address)!, byteCount: Self.size)
    }
}

/// The CPU's registers go into the area: the thread leaves its CPU. Interrupts are masked.
@unsafe public func leaveUser(_ area: UInt64) {
    // Sound: the caller's area, of the running thread.
    unsafe user_registers_save(UnsafeMutableRawPointer(bitPattern: UInt(area))!)
}

/// The area's registers go into the CPU's: its thread gets a CPU. Interrupts are masked.
@unsafe public func enterUser(_ area: UInt64) {
    // Sound: the caller's area, of the thread that runs next.
    unsafe user_registers_restore(UnsafeRawPointer(bitPattern: UInt(area))!)
}

/// The base that the running thread's program reaches its thread's data by: amd64's
/// %fs.base, arm64's TPIDR_EL0. riscv64 has `tp`, which is in the frame.
#if arch(x86_64)
/// `EINVAL` outside the user half: WRMSR faults for an address that is not canonical.
public func setUserFsBase(_ address: UInt64) throws(Errno) {
    if !AMD64UserRules.isReachable(address) { throw .EINVAL }
    amd64_wrmsr(0xc000_0100, address)
}

/// It is in KERNEL_GS_BASE while the kernel runs.
public func setUserGsBase(_ address: UInt64) throws(Errno) {
    if !AMD64UserRules.isReachable(address) { throw .EINVAL }
    amd64_wrmsr(UInt32(AMD64_MSR_KERNEL_GS_BASE), address)
}
#elseif arch(arm64)
public func setUserThreadPointer(_ address: UInt64) {
    arm64_write_tpidr_el0(address)
}
#endif
#endif
