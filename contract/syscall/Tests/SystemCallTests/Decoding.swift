// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Testing
import Vfs

@testable import SystemCalls

private func words(_ values: UInt...) -> SyscallWords {
    var words = SyscallWords(repeating: 0)
    for index in values.indices { words[index] = values[index] }
    return words
}

private func errno<C: CallDecoding>(_: C.Type, _ words: SyscallWords) -> Errno? {
    do throws(Errno) {
        _ = try C(words)
        return nil
    } catch {
        return error
    }
}

@Test func aDescriptorIsAnInt() throws {
    #expect(try Close(words(0x7_0000_0003)).file == Descriptor(3))
    #expect(try Close(words(UInt.max)).file == Descriptor(-1))
    #expect(try Dup(words(0x1_8000_0000)).file == Descriptor(Int32.min))
    let pair = try Dup2(words(5, 0xffff_ffff_0000_0009))
    #expect(pair.from == Descriptor(5) && pair.to == Descriptor(9))
}

@Test func umaskKeepsStocksBits() throws {
    for bit in 0..<64 {
        let kept: UInt16 = bit < 12 ? 1 << bit : 0
        #expect(try Umask(words(1 << bit)).mask == kept, "bit \(bit)")
    }
    #expect(try Umask(words(UInt.max)).mask == 0o7777)
}

@Test func aLengthIsNeverNegative() throws {
    let call = try Read(words(3, 0x1000, UInt(Int.max)))
    #expect(call.count == Int.max && call.buffer.rawValue == 0x1000 && call.file == Descriptor(3))
    #expect(errno(Read.self, words(3, 0, 1 << 63)) == .EINVAL)
    #expect(errno(Write.self, words(3, 0, UInt.max)) == .EINVAL)
    let write = try Write(words(4, 0x2000, 7))
    #expect(write.count == 7 && write.buffer.rawValue == 0x2000 && write.file == Descriptor(4))
}

@Test func aVectorCountIsAnUnsignedInt() throws {
    for make in [true, false] {
        let list = make ? try Readv(words(1, 0x3000, 0x5_0000_0400)).vectors
            : try Writev(words(1, 0x3000, 0x5_0000_0400)).vectors
        #expect(list.count == 1024 && list.start.rawValue == 0x3000)
    }
    #expect(errno(Readv.self, words(1, 0, 1025)) == .EINVAL)
    #expect(errno(Writev.self, words(1, 0, 0xffff_ffff)) == .EINVAL)
    #expect(errno(Writev.self, words(1, 0, 0x1_0000_0000)) == nil)
}

@Test func addressesAndStatusesPass() throws {
    #expect(try ThrSelf(words(UInt.max)).id.rawValue == UInt.max)
    #expect(try ThrExit(words(8)).state.rawValue == 8)
    #expect(try CapGetmode(words(16)).mode.rawValue == 16)
    #expect(try Exit(words(0x1_ffff_ffff)).status == -1)
}

@Test func aRangeEndsWithTheProgramsHalf() {
    #expect(programRange(0x1000, 16).count == 16)
    #expect(programRange(UserRange.end - 4, 16).count == 4)
    #expect(programRange(0x1000, Int.max).count == Int(UserRange.end - 0x1000))
    // Past the end, the copy fails where the first byte would be.
    #expect(programRange(UserRange.end, 16).start == 0)
    #expect(programRange(UInt.max, 16).start == 0)
}

@Test func execveTakesThreeAddressesAndAnInt() throws {
    let execve = try Execve(words(0x1000, 0x2000, UInt.max))
    #expect(execve.path.rawValue == 0x1000 && execve.arguments.rawValue == 0x2000 && execve.environment.rawValue == UInt.max)
    let fexecve = try Fexecve(words(0x1_ffff_ffff, 0x3000, 0))
    #expect(fexecve.file == -1 && fexecve.arguments.rawValue == 0x3000 && fexecve.environment.rawValue == 0)
}
