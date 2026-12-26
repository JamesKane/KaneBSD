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

// What a signal frame and `sigreturn` read and write in an area.
extension UserRegisters {
    #if arch(x86_64)
    /// What XCR0 has, which says which state is there. 0 without XSAVE.
    public static var stateComponents: UInt64 { amd64_has_xsave != 0 ? amd64_xcr0 : 0 }
    private static var floatingStart: Int { stateOffset / 8 }
    private static var floatingCount: Int { (size - stateOffset) / 8 }
    #elseif arch(arm64)
    /// q0 to q31, FPCR and FPSR. TPIDR_EL0 comes after them.
    private static var floatingStart: Int { 0 }
    private static var floatingCount: Int { 66 }
    #elseif arch(riscv64)
    /// f0 to f31 and fcsr.
    private static var floatingStart: Int { 0 }
    private static var floatingCount: Int { 33 }
    #endif

    /// The floating point and vector state, as `user.S` keeps it: on amd64 what XSAVE or
    /// FXSAVE writes.
    public var floatingState: Span<UInt64> {
        @_lifetime(borrow self) borrowing get {
            // Sound: the words are inside the area, which is aligned to 64.
            let start = unsafe UnsafePointer<UInt64>(bitPattern: address)!.advanced(by: Self.floatingStart)
            // Sound: the span cannot outlive `self`, which holds the area.
            let span = unsafe Span(_unsafeStart: start, count: Self.floatingCount)
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }

    public var mutableFloatingState: MutableSpan<UInt64> {
        @_lifetime(&self) mutating get {
            // Sound: as above.
            let start = unsafe UnsafeMutablePointer<UInt64>(bitPattern: address)!.advanced(by: Self.floatingStart)
            // Sound: the same, and nothing else reaches the area through `self` meanwhile.
            let span = unsafe MutableSpan(_unsafeStart: start, count: Self.floatingCount)
            return unsafe _overrideLifetime(span, mutating: &self)
        }
    }

    /// The floating point state of a new program, and nothing else changed: what amd64 gives a
    /// signal's handler.
    public mutating func startFloatingState() {
        var state = mutableFloatingState
        for index in state.indices { state[index] = 0 }
        #if arch(x86_64)
        // FCW and MXCSR: zeros would unmask every exception.
        state[0] = 0x37f
        state[3] = 0x1f80
        #endif
    }

    #if arch(x86_64)
    private func word(_ offset: Int) -> UInt64 {
        // Sound: `offset` is one of the words before the state, inside the area.
        unsafe UnsafeRawPointer(bitPattern: address)!.load(fromByteOffset: offset, as: UInt64.self)
    }

    public var fsBase: UInt64 { word(0) }
    public var gsBase: UInt64 { word(8) }
    /// %ds, %es, %fs and %gs.
    public var selectors: (ds: UInt16, es: UInt16, fs: UInt16, gs: UInt16) {
        let both = word(16)
        return (UInt16(truncatingIfNeeded: both), UInt16(truncatingIfNeeded: both >> 16),
                UInt16(truncatingIfNeeded: both >> 32), UInt16(truncatingIfNeeded: both >> 48))
    }

    /// `EINVAL` outside the user half, and nothing changed.
    public mutating func setBases(fs: UInt64, gs: UInt64) throws(Errno) {
        if !AMD64UserRules.isReachable(fs) || !AMD64UserRules.isReachable(gs) { throw .EINVAL }
        // Sound: the two words at the start of the area.
        unsafe UnsafeMutableRawPointer(bitPattern: address)!.storeBytes(of: fs, as: UInt64.self)
        // Sound: the same.
        unsafe UnsafeMutableRawPointer(bitPattern: address)!.storeBytes(of: gs, toByteOffset: 8, as: UInt64.self)
    }
    #endif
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
