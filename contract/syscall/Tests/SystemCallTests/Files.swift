// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Testing
import Vfs

@testable import SystemCalls

// The decoders of the file system's calls, with every bit of every word of flags. The numbers
// are those of `sys/fcntl.h` and its neighbours, written out here again.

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

/// What one bit of a word of flags is to do.
private func everyBit(
    of width: Int = 32, allowed: Set<Int>, _ error: (UInt) -> Errno?, _ comment: Comment
) {
    for bit in 0..<width {
        let got = error(1 << bit)
        #expect(got == (allowed.contains(bit) ? nil : .EINVAL), "\(comment), bit \(bit)")
    }
}

@Test func openTakesStocksFlags() throws {
    // All but `O_PATH` (22), `O_NAMEDATTR` (26) and what no flag is (12, 13, 14, 28...).
    let allowed = Set([0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 15, 16, 17, 18, 19, 20, 21, 23, 24, 25, 27])
    everyBit(allowed: allowed, { errno(Open.self, words(0, $0)) }, "open")
    everyBit(allowed: allowed, { errno(Openat.self, words(3, 0, $0)) }, "openat")
    #expect(errno(Open.self, words(0, 3)) == .EINVAL)
    #expect(errno(Open.self, words(0, 0x4_0001)) == .EINVAL)
    #expect(errno(Open.self, words(0, 0x4_0000)) == nil)
    // Only the low half of the word counts.
    #expect(errno(Open.self, words(0, 0xffff_ffff_0000_0000)) == nil)

    func request(_ flags: UInt) throws -> OpenRequest { try Open(words(0, flags, 0o107777)).request }
    #expect(try request(0).mode == .read)
    #expect(try request(1).mode == .write)
    #expect(try request(2).mode == .read | .write)
    #expect(try request(0x4_0000).mode == .run)
    #expect(try request(0).creationMode == 0o7777)
    for (flag, mode) in [(0x4, OpenMode.doNotWait), (0x8, .append), (0x40, .signals), (0x80, .synchronise),
                         (0x100_0000, .synchroniseData), (0x1_0000, .direct)] as [(UInt, OpenMode)] {
        #expect(try request(flag).mode == .read | mode, "\(flag)")
    }
    for (flag, option) in [(0x100, OpenOptions.noFollow), (0x200, .create), (0x400, .truncate), (0x800, .exclusive),
                           (0x2_0000, .directory), (0x80_0000, .beneath), (0x200_0000, .emptyPath)]
        as [(UInt, OpenOptions)] {
        #expect(try request(flag).options == option, "\(flag)")
    }
    #expect(try request(0x10_0000).descriptorFlags == .closeOnExec)
    #expect(try request(0x800_0000).descriptorFlags == .closeOnFork)
    #expect(try request(0x10).lock == .shared)
    #expect(try request(0x20).lock == .exclusive)
    #expect(try request(0x30).lock == .exclusive)
    let at = try Openat(words(0xffff_ffff_ffff_ff9c, 0x1000)).request.at
    #expect(at.directory == PathAt.workingDirectory && at.path.rawValue == 0x1000)
}

@Test func theAtCallsKeepTheirOwnFlags() throws {
    // `AT_SYMLINK_NOFOLLOW` 9, `AT_RESOLVE_BENEATH` 13, `AT_EMPTY_PATH` 14.
    let usual = Set([9, 13, 14])
    everyBit(allowed: usual, { errno(Fstatat.self, words(0, 0, 0, $0)) }, "fstatat")
    everyBit(allowed: usual, { errno(Fchmodat.self, words(0, 0, 0, $0)) }, "fchmodat")
    everyBit(allowed: usual, { errno(Fchownat.self, words(0, 0, 0, 0, $0)) }, "fchownat")
    everyBit(allowed: usual, { errno(Chflagsat.self, words(0, 0, 0, $0)) }, "chflagsat")
    everyBit(allowed: usual, { errno(Utimensat.self, words(0, 0, 0, $0)) }, "utimensat")
    // `AT_EACCESS` 8.
    everyBit(allowed: usual.union([8]), { errno(Faccessat.self, words(0, 0, 0, $0)) }, "faccessat")
    // `AT_SYMLINK_FOLLOW` 10.
    everyBit(allowed: [10, 13, 14], { errno(Linkat.self, words(0, 0, 0, 0, $0)) }, "linkat")
    // `AT_REMOVEDIR` 11.
    everyBit(allowed: [11, 13], { errno(Unlinkat.self, words(0, 0, $0)) }, "unlinkat")
    everyBit(allowed: [11, 13], { errno(Funlinkat.self, words(0, 0, 0, $0)) }, "funlinkat")

    #expect(try Fstatat(words(3, 0, 0, 0x200)).options == .noFollow)
    #expect(try Fstatat(words(3, 0, 0, 0x2000)).options == .beneath)
    #expect(try Fstatat(words(3, 0, 0, 0x4000)).options == .emptyPath)
    #expect(try Faccessat(words(3, 0, 4, 0x100)).request.isEffective)
    #expect(try !Faccessat(words(3, 0, 4, 0)).request.isEffective)
    #expect(try Eaccess(words(0, 4)).request.isEffective)
    #expect(try !Access(words(0, 4)).request.isEffective)
    #expect(try Linkat(words(0, 0, 0, 0, 0x400)).request.options == .followSource)
    #expect(try Link(words(0, 0)).request.options == .followSource)
    #expect(try Unlinkat(words(0, 0, 0x800)).request.isDirectory)
    #expect(try Unlinkat(words(0, 0, 0x2000)).request.isBeneath)
    // `FD_NONE` is -200.
    #expect(try Funlinkat(words(0, 0, 0xffff_ff38, 0)).request.file == nil)
    #expect(try Funlinkat(words(0, 0, 7, 0)).request.file == Descriptor(7))
}

@Test func theOtherWordsOfFlags() throws {
    // `R_OK`, `W_OK` and `X_OK`.
    everyBit(allowed: [0, 1, 2], { errno(Access.self, words(0, $0)) }, "access")
    everyBit(allowed: [0, 1], { errno(Renameat2.self, words(0, 0, 0, 0, $0)) }, "renameat2")
    #expect(errno(Renameat2.self, words(0, 0, 0, 0, 3)) == .EINVAL)
    #expect(try Renameat2(words(0, 0, 0, 0, 1)).request.noReplace)
    #expect(try Renameat2(words(0, 0, 0, 0, 2)).request.exchange)
    // `CLOSE_RANGE_CLOEXEC` 4, `CLOSE_RANGE_CLOFORK` 8.
    everyBit(allowed: [2, 3], { errno(CloseRange.self, words(0, 0, $0)) }, "close_range")
    #expect(try CloseRange(words(1, 2, 4)).marks == .closeOnExec)
    #expect(try CloseRange(words(1, 2, 8)).marks == .closeOnFork)
    // `O_NONBLOCK`, `O_CLOEXEC`, `O_CLOFORK`.
    everyBit(allowed: [2, 20, 27], { errno(Pipe2.self, words(0, $0)) }, "pipe2")
    #expect(try Pipe2(words(0, 4)).mode == .doNotWait)
    #expect(try Pipe2(words(0, 0x10_0000)).flags == .closeOnExec)
    #expect(try Pipe2(words(0, 0x800_0000)).flags == .closeOnFork)
    // Stock's `CAP_FCNTL_ALL`.
    everyBit(allowed: [3, 4, 5, 6], { errno(CapFcntlsLimit.self, words(0, $0)) }, "cap_fcntls_limit")
    for bit in 0..<32 {
        #expect(errno(CopyFileRange.self, words(0, 0, 1, 0, 1, 1 << bit)) == .EINVAL, "copy_file_range, bit \(bit)")
    }
    // `flock`: `LOCK_UN` before `LOCK_EX` before `LOCK_SH`, and other bits are not looked at.
    for how in 0..<UInt(16) {
        let call = try Flock(words(0, how | 0x100))
        let wanted: FileLock? = how & 8 != 0 ? FileLock.none : how & 2 != 0 ? .exclusive : how & 1 != 0 ? .shared : nil
        #expect(call.lock == wanted && call.doNotWait == (how & 4 != 0), "flock \(how)")
    }
}

@Test func lengthsCountsAndSizes() throws {
    #expect(errno(Readlink.self, words(0, 0, 1 << 63)) == .EINVAL)
    #expect(errno(Readlinkat.self, words(0, 0, 0, 1 << 63)) == .EINVAL)
    #expect(errno(Pread.self, words(0, 0, 1 << 63)) == .EINVAL)
    #expect(errno(Pwrite.self, words(0, 0, UInt.max)) == .EINVAL)
    #expect(errno(Preadv.self, words(0, 0, 1025)) == .EINVAL)
    #expect(errno(Pwritev.self, words(0, 0, 1025)) == .EINVAL)
    #expect(errno(Getdirentries.self, words(0, 0, 1 << 63)) == .EINVAL)
    #expect(errno(Truncate.self, words(0, UInt.max)) == .EINVAL)
    #expect(errno(Ftruncate.self, words(0, 1 << 63)) == .EINVAL)
    #expect(try Pread(words(3, 0, 1, UInt.max)).request.position == -1)
    #expect(try Lseek(words(3, UInt.max, 0x7_0000_0002)).whence == 2)
    #expect(errno(Getcwd.self, words(0, 1)) == .EINVAL)
    #expect(try Getcwd(words(0, 2)).count == 2)
    #expect(try Getcwd(words(0, UInt.max)).count == 1024)
    #expect(errno(CapIoctlsLimit.self, words(0, 0, 257)) == .EINVAL)
    #expect(try CapIoctlsLimit(words(0, 0, 256)).count == 256)
    #expect(try CapIoctlsGet(words(0, 0, UInt.max)).most == 256)
    #expect(errno(CapRightsGet.self, words(1, 0, 0)) == .EINVAL)
    #expect(try CapRightsGet(words(0x1_0000_0000, 3, 0)).file == Descriptor(3))
    #expect(errno(Getfsstat.self, words(0, UInt.max, 1)) == .EINVAL)
    for mode in [0, 1, 2, 3, 4] as [UInt] {
        #expect(errno(Getfsstat.self, words(0, 0, mode)) == (mode == 1 || mode == 2 ? nil : .EINVAL), "mode \(mode)")
    }
    #expect(try CopyFileRange(words(0, 0, 1, 0, UInt.max, 0)).count == Int.max)
}

@Test func whatIsChangedOfAFile() throws {
    #expect(try Chmod(words(0, 0o177777)).change.mode == 0o7777)
    let chown = try Chown(words(0, UInt.max, 7)).change
    #expect(chown.owner == nil && chown.group == 7)
    #expect(errno(Chflags.self, words(0, UInt.max)) == .EOPNOTSUPP)
    #expect(try Fchflags(words(3, 2)).change.flags == 2)
}

@Test func mknodatMakesFourKinds() throws {
    for type in 0..<UInt(16) {
        let made = errno(Mknodat.self, words(0, 0, type << 12, 0))
        #expect(made == ([1, 2, 6, 14].contains(type) ? nil : .EINVAL), "type \(type)")
    }
    #expect(errno(Mknodat.self, words(0, 0, 0o010000, 1)) == .EINVAL)
    #expect(try Mknodat(words(0, 0, 0o027777, 5)).mode == 0o7777)
}

@Test func anIoctlsNumberSaysWhatItCopies() throws {
    // `IOC_VOID` 0x2000_0000, `IOC_OUT` 0x4000_0000, `IOC_IN` 0x8000_0000.
    #expect(errno(IoctlCall.self, words(0, 0x1234)) == .ENOTTY)
    #expect(errno(IoctlCall.self, words(0, 0x4000_7401)) == .ENOTTY)
    #expect(errno(IoctlCall.self, words(0, 0x2008_7401)) == .ENOTTY)
    #if arch(x86_64)
    #expect(errno(IoctlCall.self, words(0, 0x8000_7401)) == nil)
    #else
    #expect(errno(IoctlCall.self, words(0, 0x8000_7401)) == .ENOTTY)
    #endif
    // Only 32 bits of the number count.
    #expect(try IoctlCall(words(0, 0x5_2000_6601)).code.rawValue == 0x2000_6601)
    let winsize = try IoctlCall(words(0, 0x4008_7468, 0x1000))
    #expect(winsize.size == 8 && winsize.value == nil && winsize.data == 0x1000)
    // A code with an `int` that copies nothing: the word is the value.
    let void = try IoctlCall(words(0, 0x2004_745f, 9))
    #expect(void.size == 0 && void.value == 9)
}

@Test func fcntlPassesItsWords() throws {
    let call = try Fcntl(words(0x1_0000_0003, 0x5_0000_0004, UInt.max))
    #expect(call.file == Descriptor(3) && call.command == 4 && call.argument == UInt.max)
}
