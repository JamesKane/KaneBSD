// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// Where traps of programs and of the kernel's copies from them go (docs/lld/syscall-path.md,
// The steps, and Memory of the program), and what each CPU needs before it runs a program.

/// What the layer above does with them. Plain functions: they capture nothing. All are called
/// on the thread's stack with interrupts masked, and return with them masked.
public struct UserTrapHandlers {
    let trap: @convention(thin) (Trap) -> Void
    let interrupted: @convention(thin) () -> Void
    let copyFault: @convention(thin) (PageFault) -> Bool

    /// `trap`: a system call, fault or other trap of the program's. It does all up to the
    /// way back. `interrupted`: the way back, after an interrupt's handler. `copyFault`: a
    /// copy faulted at an address of the program's; true to try the access again.
    public init(trap: @convention(thin) (Trap) -> Void, interrupted: @convention(thin) () -> Void,
                copyFault: @convention(thin) (PageFault) -> Bool) {
        self.trap = trap
        self.interrupted = interrupted
        self.copyFault = copyFault
    }
}

/// Until it is started, a trap from user mode is as any other: the boot's tests have it so.
public let userTrapHandlers = Late<UserTrapHandlers>()

private let copyTraps = Atomic<UInt64>(0)
private let openCopyTraps = Atomic<UInt64>(0)

private let interrupts = Atomic<UInt64>(0)

/// How often an interrupt came while a program ran, for the tests.
public func userInterrupts() -> UInt64 { interrupts.load(ordering: .relaxed) }

/// From `deliver`.
func noteUserInterrupt() { interrupts.wrappingAdd(1, ordering: .relaxed) }

/// How often a trap came in the middle of a copy, for the tests.
public func userCopyTraps() -> UInt64 { copyTraps.load(ordering: .relaxed) }

/// How many of those found the program's pages still open to the kernel, which is a bug.
public func userCopyTrapsLeftOpen() -> UInt64 { openCopyTraps.load(ordering: .relaxed) }

/// Whether the kernel can reach a program's pages just now: only inside a copy.
public func isUserAccessOpen() -> Bool { user_access_is_open() }

extension trap_frame {
    /// Whether the trap came from a program.
    public var isFromUser: Bool {
        #if arch(x86_64)
        cs & 3 != 0
        #elseif arch(arm64)
        spsr & 0xf == 0
        #elseif arch(riscv64)
        sstatus & UInt64(RISCV_SSTATUS_SPP) == 0
        #endif
    }
}

/// What becomes of a trap inside a copy routine.
enum CopyTrap {
    /// Back to the instruction.
    case retry
    /// Back to the routine's way out, which says `EFAULT`.
    case fail
    /// As any trap of the kernel: an interrupt, or a panic.
    case deliver
}

/// `trap` came at an instruction of a copy routine. A fault at a kernel address there is a
/// bug of ours, and takes no fixup.
func copyTrap(_ trap: Trap) -> CopyTrap {
    copyTraps.wrappingAdd(1, ordering: .relaxed)
    if user_access_is_open() { openCopyTraps.wrappingAdd(1, ordering: .relaxed) }
    guard case .page(let fault) = trap, fault.address < UserRange.end else { return .deliver }
    return userTrapHandlers.isStarted && userTrapHandlers.value.copyFault(fault) ? .retry : .fail
}

// MARK: Each CPU

/// What this CPU needs before it runs a program, and what guards the kernel from programs'
/// pages: amd64's SMEP and SMAP and `syscall`, arm64's PAN. Once on each CPU, with
/// interrupts masked. The first CPU also reports what there is.
public func startUserSupportHere() {
    #if arch(x86_64)
    let features = amd64_cpuid(0, 0).eax >= 7 ? amd64_cpuid(7, 0).ebx : 0
    let hasSmep = features & 1 << 7 != 0, hasSmap = features & 1 << 20 != 0
    let hasXsave = amd64_cpuid(1, 0).ecx & 1 << 26 != 0
    var xcr0: UInt64 = 0
    // TSD, PCE, FSGSBASE and PKE off, which firmware may have left on.
    var cr4 = cpu_read_cr4() & ~(1 << 2 | 1 << 8 | 1 << 16 | 1 << 22)
    if hasXsave {
        cr4 |= 1 << 18
        // x87, SSE, AVX and AVX-512, as far as the CPU has them.
        let supported = amd64_cpuid(0xd, 0)
        xcr0 = (UInt64(supported.edx) << 32 | UInt64(supported.eax)) & 0xe7
    }
    // The flags that `stac` and `clac` change are known before CR4 makes them matter.
    amd64_set_features(hasSmap, hasXsave, xcr0)
    if hasSmep { cr4 |= 1 << 20 }
    if hasSmap { cr4 |= 1 << 21 }
    amd64_write_cr4(cr4)
    if hasXsave { amd64_write_xcr0(xcr0) }
    amd64_clear_access_flags()
    // The size for what XCR0 has now.
    let size = 64 + (hasXsave ? Int(amd64_cpuid(0xd, 0).ebx) : 512)
    // STAR: `syscall` takes the kernel's selectors from bits 32 up, and `sysretq` the
    // program's from bits 48 up, as 16 and 8 more than what is there.
    amd64_wrmsr(0xc000_0081, 0x33 << 48 | UInt64(AMD64_KERNEL_CS) << 32)
    amd64_wrmsr(0xc000_0082, amd64_syscall_address())
    // SFMASK: TF, IF, DF, IOPL, NT and AC off as `syscall` arrives.
    amd64_wrmsr(0xc000_0084, 0x4_7700)
    // IA32_SYSENTER_CS: `sysenter` then faults in the program.
    amd64_wrmsr(0x174, 0)
    // EFER.SCE.
    amd64_wrmsr(UInt32(AMD64_MSR_EFER), amd64_rdmsr(UInt32(AMD64_MSR_EFER)) | 1)
    #elseif arch(arm64)
    let hasPan = arm64_memory_features_1() >> 20 & 0xf != 0
    let monitor = arm64_debug_features() >> 8 & 0xf
    arm64_start_programs(hasPan, monitor != 0 && monitor != 0xf)
    let size = 544
    #elseif arch(riscv64)
    riscv_start_programs()
    let size = 264
    #endif
    // The first to get here sets it and says what there is. The CPUs are alike.
    guard userRegistersBytes.compareExchange(expected: 0, desired: size, ordering: .relaxed).exchanged else { return }
    #if arch(x86_64)
    log("  programs: SMEP \(hasSmep ? "on" : "not there"), SMAP \(hasSmap ? "on" : "not there"), \(hasXsave ? "XSAVE" : "FXSAVE"), XCR0 \(hex: xcr0), \(size) bytes of registers")
    #elseif arch(arm64)
    log("  programs: PAN \(hasPan ? "on" : "not there"), \(size) bytes of registers")
    #elseif arch(riscv64)
    log("  programs: SUM off but in copies, \(size) bytes of registers")
    #endif
}

/// Goes to the program whose frame is at the top of this thread's stack, which ends at
/// `stackTop`. Interrupts are masked. Whatever else the stack had is given up.
@unsafe public func returnToProgram(stackTop: UInt64) -> Never {
    // Sound: the caller's own stack, at whose top a frame is that `UserFrame` wrote or a trap saved.
    let frame = unsafe UnsafeMutableRawPointer(bitPattern: UInt(userFrameAddress(stackTop: stackTop)))!
        .assumingMemoryBound(to: trap_frame.self)
    // Sound: the same.
    unsafe user_return(frame)
}
#endif
