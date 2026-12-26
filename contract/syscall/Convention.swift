// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

// Where each ISA has a call's number and words, as stock's `cpu_fetch_syscall_args`
// (docs/lld/syscall-path.md, The steps, 4). Nothing here touches a register, so the host's
// tests check all three.

public struct CallConvention: Equatable, Sendable {
    /// How many argument registers a call has.
    public let registers: Int
    /// Whether words that the registers do not hold are on the program's stack. The others
    /// have a register for each word that a call can have.
    public let hasStackWords: Bool

    public static var amd64: CallConvention { CallConvention(registers: 6, hasStackWords: true) }
    public static var arm64: CallConvention { CallConvention(registers: 8, hasStackWords: false) }
    public static var riscv64: CallConvention { CallConvention(registers: 8, hasStackWords: false) }

    public static var native: CallConvention {
        #if arch(x86_64)
        amd64
        #elseif arch(arm64)
        arm64
        #elseif arch(riscv64)
        riscv64
        #endif
    }

    /// `SYS_syscall` and `SYS___syscall`, whose first word is the number of the real call.
    static var indirect: UInt32 { 0 }
    static var wideIndirect: UInt32 { 198 }
}

/// A call as the registers asked for it.
public struct CallEntry {
    /// Stock's number is a `u_int`: what the register has above it does not count.
    public var number: UInt32
    public var words: SyscallWords
    /// How many of `words` came from registers. A call with more words has the others on the
    /// stack, where `hasStackWords`.
    public var held: Int

    /// `register` is the one with the number. `argument(n)` is argument register n, from 0,
    /// below `convention.registers`.
    @inline(__always)
    public init(_ convention: CallConvention, register: UInt64, argument: (Int) -> UInt64) {
        number = UInt32(truncatingIfNeeded: register)
        words = SyscallWords(repeating: 0)
        var first = 0
        if number == CallConvention.indirect || number == CallConvention.wideIndirect {
            number = UInt32(truncatingIfNeeded: argument(0))
            first = 1
        }
        held = convention.registers - first
        for index in 0..<held { words[index] = UInt(truncatingIfNeeded: argument(first + index)) }
    }

    /// How many words are still to be read from the stack, for a call of `count` words. The
    /// first of them is the word after the return address, and goes to `words[held]`.
    public func wordsOnStack(of count: Int, _ convention: CallConvention) -> Int {
        convention.hasStackWords && count > held ? count - held : 0
    }
}
