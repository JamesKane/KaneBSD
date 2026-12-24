// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation

/// The stacks that are known, for a panic's walk. There is one until M1 has threads.
@c @implementation
public func stack_of(_ address: UInt64) -> memory_range {
    let low = boot_stack_low(), high = boot_stack_high()
    if address >= low, address < high { return memory_range(low: low, high: high) }
    #if arch(x86_64)
    // CPU 0's emergency stacks. A handler there may panic.
    for number: UInt32 in 0..<4 {
        let top = amd64_emergency_top(number)
        if address >= top - StackSlot.stackSize, address < top {
            return memory_range(low: top - StackSlot.stackSize, high: top)
        }
    }
    #elseif arch(arm64)
    let emergency = memory_range(low: arm64_emergency_stack_low(), high: arm64_emergency_stack_high())
    if address >= emergency.low, address < emergency.high { return emergency }
    #elseif arch(riscv64)
    let emergency = memory_range(low: riscv_emergency_stack_low(), high: riscv_emergency_stack_high())
    if address >= emergency.low, address < emergency.high { return emergency }
    #endif
    return memory_range(low: 0, high: 0)
}

/// A value for the stack check's guard: from the firmware's random numbers where the loader
/// brought some, and else only from the counter, which is far easier to guess.
public func chooseStackGuard(_ loader: borrowing LoaderMetadata) -> UInt64 {
    let entropy = loader.entropy()
    var value = (entropy ?? 0) ^ cpu_counter()
    // The end of splitmix64, so that each bit of the sources reaches every bit.
    value = (value ^ value >> 30) &* 0xbf58_476d_1ce4_e5b9
    value = (value ^ value >> 27) &* 0x94d0_49bb_1331_11eb
    value ^= value >> 31
    log(entropy == nil ? "  stack guard from the counter" : "  stack guard from the loader's entropy and the counter")
    // The low byte is zero: a string that overruns cannot write it back.
    return value & ~0xff
}

/// The compiler's stack check calls this when a function has overwritten its guard.
@c(__stack_chk_fail)
public func stackCheckFailed() -> Never {
    panic("stack check failed")
}
