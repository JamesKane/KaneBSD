// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Testing

@testable import SystemCalls

// The decoders of the memory calls: stock's checks, in stock's order.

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

private var none: UInt { UInt.max }

/// An anonymous private mapping with `flags` more.
private func anonymous(_ flags: UInt, protection: UInt = 1, at: UInt = 0, length: UInt = 4096) -> SyscallWords {
    words(at, length, protection, 0x1002 | flags, none, 0)
}

@Test func pagesAreRoundedOutwards() {
    #expect(Pages(0x1001, 1) == Pages(0x1000, 0x1000))
    #expect(Pages(0x1fff, 2)?.count == 2)
    #expect(Pages(0x1000, 0)?.count == 0)
    #expect(Pages(UInt64.max - 4095, 4096) == nil)
    #expect(Pages(UInt64.max, 1) == nil)
    #expect(Pages(0, UInt64.max) == nil)
}

@Test func mmapTakesEachProtectionBit() {
    for bit in 0..<32 {
        let known = bit < 3 || (16..<19).contains(bit)
        // A maximum without the protection asked for is not supported.
        let wanted: Errno? = !known ? .EINVAL : bit >= 16 ? .ENOTSUP : nil
        #expect(errno(Mmap.self, anonymous(0, protection: 1 | 1 << bit)) == wanted
            || bit == 16 && errno(Mmap.self, anonymous(0, protection: 1 | 1 << bit)) == nil, "bit \(bit)")
    }
}

@Test func mmapTakesEachFlagBit() throws {
    let allowed: Set<Int> = [5, 6, 9, 11, 12, 17, 18, 19]
    for bit in 0..<24 {
        let result = errno(Mmap.self, anonymous(1 << bit))
        // Shared with private, the stack and the guard without what they need, and exclusive
        // without a place.
        let refused = bit == 0 || bit == 10 || bit == 13 || bit == 14
        if allowed.contains(bit) { #expect(result == nil, "bit \(bit)") }
        else if refused { #expect(result == .EINVAL, "bit \(bit)") }
        else if bit == 1 || bit == 4 { #expect(result == nil, "bit \(bit)") }
        else { #expect(result == .EINVAL, "bit \(bit)") }
    }
}

@Test func mmapChecksItsArguments() throws {
    #expect(errno(Mmap.self, anonymous(0, length: 0)) == .EINVAL)
    #expect(errno(Mmap.self, words(0, 1, 1, 0x1002, 3, 0)) == .EINVAL)
    #expect(errno(Mmap.self, words(0, 1, 1, 0x1002, none, 4096)) == .EINVAL)
    #expect(errno(Mmap.self, words(0, 1, 1, 0x400, none, 0)) == .EINVAL)
    #expect(try Mmap(words(0, 1, 3, 0x400, none, 0)).flags & 0x1000 != 0)
    #expect(errno(Mmap.self, words(0, 1, 0, 0x2000, none, 0)) == nil)
    #expect(errno(Mmap.self, words(0, 1, 1, 0x2000, none, 0)) == .EINVAL)
    #expect(errno(Mmap.self, words(0, 1, 0, 0x2001, none, 0)) == .EINVAL)
    #expect(errno(Mmap.self, anonymous(0, length: UInt.max)) == .ENOMEM)
    for bits: UInt in [2, 11, 64, 255] {
        #expect(errno(Mmap.self, anonymous(bits << 24)) == .EINVAL, "alignment \(bits)")
    }
    #expect(try Mmap(anonymous(1 << 24)).alignment == 1)
    #expect(try Mmap(anonymous(12 << 24)).alignment == 1)
    #expect(try Mmap(anonymous(21 << 24)).alignment == 512)
}

@Test func mmapFindsThePlaceInThePage() throws {
    let file = try Mmap(words(0, 10, 1, 2, 3, 0x1003))
    #expect(file.inPage == 3 && file.offset == 0x1000 && file.size == 4096 && file.file == 3)
    #expect(try Mmap(words(0x5003, 10, 1, 0x12, 3, 0x1003)).address == 0x5000)
    #expect(errno(Mmap.self, words(0x5000, 10, 1, 0x12, 3, 0x1003)) == .EINVAL)
    #expect(errno(Mmap.self, anonymous(0x10, at: 0xffff_ffff_ffff_f000, length: 8192)) == .EINVAL)
    #expect(errno(Mmap.self, anonymous(0x80010, at: 1 << 31)) == .EINVAL)
    #expect(try Mmap(anonymous(0x80000, at: 1 << 32)).address == 0)
}

@Test func rangesOfTheOtherCalls() throws {
    #expect(errno(Munmap.self, words(0x1000, 0)) == .EINVAL)
    #expect(errno(Munmap.self, words(UInt.max - 100, 8192)) == .EINVAL)
    #expect(try Munmap(words(0x1064, 1)).pages == Pages(0x1000, 0x1000))
    for bit in 0..<32 {
        let known = bit < 3 || (16..<19).contains(bit)
        let result = errno(Mprotect.self, words(0x1000, 1, 1 << bit))
        #expect(known ? result == nil : result == .EINVAL, "bit \(bit)")
    }
    #expect(errno(Mprotect.self, words(0x1000, 1, 3 | 1 << 16)) == .ENOTSUP)
    let capped = try Mprotect(words(0x1000, 1, 1 | 3 << 16))
    #expect(capped.protection == 1 && capped.maximum == 3)
    #expect(try Mprotect(words(0x1000, 1, 1)).maximum == nil)
    for how: UInt in 0..<4 { #expect(errno(Minherit.self, words(0, 0, how)) == nil) }
    #expect(errno(Minherit.self, words(0, 0, 4)) == .EINVAL)
    #expect(errno(Minherit.self, words(0, 0, UInt.max)) == .EINVAL)
    for flags: UInt in 0..<8 {
        #expect(errno(Msync.self, words(0, 1, flags)) == (flags & 3 == 3 ? .EINVAL : nil))
    }
    #expect(try Madvise(words(1, 2, 3)).behaviour == 3)
    #expect(try Mincore(words(1, 2, 3)).vector == 3)
    #expect(try Mlock(words(1, 2)).length == 2)
    #expect(try Munlock(words(1, 2)).address == 1)
    #expect(try Mlockall(words(3)).how == 3)
    #expect(try Break(words(5)).address == 5)
}
