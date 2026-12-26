// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Processes
import Signals
import Testing

@testable import SystemCalls

/// What a program's argument registers hold: the number of each, and a mark above 32 bits.
private func register(_ index: Int) -> UInt64 { 0xabc_0000_0000 | UInt64(index + 1) }

private func entry(_ convention: CallConvention, _ number: UInt64, first: UInt64? = nil) -> CallEntry {
    CallEntry(convention, register: number) { index in
        precondition(index < convention.registers, "a register that the ISA does not have")
        return index == 0 ? first ?? register(0) : register(index)
    }
}

private let conventions: [CallConvention] = [.amd64, .arm64, .riscv64]

@Test func theWordsAreTheRegisters() {
    for convention in conventions {
        let entry = entry(convention, 0xffff_ffff_0000_0014)
        #expect(entry.number == 20 && entry.held == convention.registers)
        for index in 0..<convention.registers { #expect(entry.words[index] == UInt(register(index))) }
        for index in convention.registers..<8 { #expect(entry.words[index] == 0) }
    }
}

@Test func theIndirectCallsShiftTheWords() {
    for convention in conventions {
        for number: UInt64 in [0, 198, 0x1_0000_0000] {
            // The real number is a `u_int` too.
            let entry = entry(convention, number, first: 0x9_0000_0004)
            #expect(entry.number == 4 && entry.held == convention.registers - 1)
            for index in 0..<entry.held { #expect(entry.words[index] == UInt(register(index + 1))) }
        }
        // Only once: what follows is the call's, whatever it is.
        #expect(entry(convention, 0, first: 198).number == 198)
    }
}

@Test func onlyAmd64HasWordsOnTheStack() {
    let amd64 = entry(.amd64, 7)
    #expect(amd64.wordsOnStack(of: 6, .amd64) == 0)
    #expect(amd64.wordsOnStack(of: 7, .amd64) == 1)
    #expect(entry(.amd64, 0, first: 7).wordsOnStack(of: 7, .amd64) == 2)
    #expect(entry(.arm64, 0, first: 7).wordsOnStack(of: 7, .arm64) == 0)
    #expect(entry(.riscv64, 198, first: 7).wordsOnStack(of: 7, .riscv64) == 0)
}

@Test func aReplyFillsTheFrame() {
    #expect(FrameWrite(.value(7)) == .result(7, nil))
    #expect(FrameWrite(.pair(7, 8)) == .result(7, 8))
    #expect(FrameWrite(.registersAreSet) == .nothing)
    #expect(FrameWrite(.threadEnds) == .result(0, nil))
    #expect(FrameWrite(.processEnds(.exited(2))) == .result(0, nil))
}

@Test func aFailureIsAnErrorARestartOrASignal() {
    #expect(Refused(.errno(.EBADF), restarts: true) == Refused(.errno(.EBADF), restarts: false))
    #expect(Refused(.errno(.EBADF), restarts: true).write == .error(.EBADF))
    #expect(Refused(.interrupted(restart: true), restarts: true).write == .restart)
    #expect(Refused(.interrupted(restart: true), restarts: false).write == .error(.EINTR))
    #expect(Refused(.interrupted(restart: false), restarts: true).write == .error(.EINTR))
    let tooLarge = Refused(.overFileLimit, restarts: true)
    #expect(tooLarge.write == .error(.EFBIG) && tooLarge.signal == .fileSize)
    #expect(Refused(.errno(.EPERM), restarts: false).signal == nil)
}
