// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import CFoundation
import KernelFoundation

/// How many slots the kernel hands out for stacks and mappings (core/mem/KernelSpace.swift).
public var threadStackSlots: Int { Int((4 << 30) / StackSlot.size) }

/// A byte for each slot of the dynamic region, 1 while it is a thread's stack. Nil until
/// there are threads.
// Sound: written once, before it is used; then each byte by the owner of its slot.
nonisolated(unsafe) private var threadStacks: UnsafeMutablePointer<UInt8>? = nil

/// `bytes` is `threadStackSlots` zeroed bytes, which stay. Once.
@unsafe public func setThreadStackTable(_ bytes: UnsafeMutablePointer<UInt8>) {
    // Sound: the caller promises the memory, and nobody uses the table yet.
    unsafe threadStacks = bytes
}

private func threadSlot(of address: UInt64) -> Int? {
    let base = AddressMap.kernel.dynamic.start
    if address < base || address - base >= UInt64(threadStackSlots) * StackSlot.size { return nil }
    return Int((address - base) / StackSlot.size)
}

/// `top` is the end of a stack in the dynamic region, which a thread has from now on, or
/// gives up.
@unsafe public func setThreadStack(top: UInt64, isInUse: Bool) {
    guard let slot = threadSlot(of: top - 1) else { return }
    // Sound: inside the table, and only the stack's owner writes it.
    unsafe threadStacks?[slot] = isInUse ? 1 : 0
}

/// The name of the thread that runs here, up to a zero.
public typealias ThreadNameSource = @convention(thin) () -> InlineArray<20, UInt8>

// Sound: written once, by the one CPU that runs.
nonisolated(unsafe) private var threadName: ThreadNameSource? = nil

public func setThreadNameSource(_ source: ThreadNameSource) {
    threadName = source
}

/// The panic of a stack that has overflowed, naming the thread where there are threads.
func stackOverflowPanic(trappedAt address: UInt64, frame: UInt64) -> Never {
    if let source = threadName {
        let name = source()
        var length = 0
        while length < 20 && name[length] != 0 { length += 1 }
        panic("stack overflow in thread \(name.span.extracting(first: length))", trappedAt: address, frame: frame)
    }
    panic("stack overflow", trappedAt: address, frame: frame)
}

/// The stacks that are known, for a panic's walk: the boot's, and those of threads.
@c @implementation
public func stack_of(_ address: UInt64) -> memory_range {
    let low = boot_stack_low(), high = boot_stack_high()
    if address >= low, address < high { return memory_range(low: low, high: high) }
    // Sound: a byte of the table, which stays.
    if let slot = threadSlot(of: address), let table = unsafe threadStacks, unsafe table[slot] != 0 {
        let top = AddressMap.kernel.dynamic.start + UInt64(slot + 1) * StackSlot.size
        if address >= top - StackSlot.stackSize { return memory_range(low: top - StackSlot.stackSize, high: top) }
    }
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
