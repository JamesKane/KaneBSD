// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation
import Testing

@testable import SystemCalls

// The decoders of the process, signal, credential and thread calls.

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

/// What a register has above an `int`.
private var above: UInt { 0xabcd_0000_0000 }

@Test func rforkTakesEachFlagByItsRule() throws {
    let allowed: [Int] = [2, 4, 5, 6, 12, 13, 14, 16, 19]
    for bit in 0..<32 {
        let flag: UInt = 1 << bit
        let wanted: Errno? = allowed.contains(bit) || bit == 31 ? nil : .EINVAL
        #expect(errno(Rfork.self, words(flag)) == wanted, "bit \(bit)")
    }
    for bit in 20..<28 {
        #expect(errno(Rfork.self, words(1 << 19 | 1 << bit)) == nil)
    }
    #expect(errno(Rfork.self, words(1 << 19 | 129 << 20)) == .EINVAL)
    #expect(errno(Rfork.self, words(1 << 2 | 1 << 12)) == .EINVAL)
    #expect(errno(Rfork.self, words(1 << 31 | 1 << 4)) == .EINVAL)
    #expect(try Rfork(words(1 << 31 | above)).isSpawn)
    let plain = try Rfork(words(1 << 4 | 1 << 2))
    #expect(!plain.isSpawn && !plain.asksMore && plain.flags == 0x14)
    for bit in [13, 14, 16, 19] { #expect(try Rfork(words(1 << bit)).asksMore, "bit \(bit)") }
}

@Test func waitsTakeTheirArguments() throws {
    let four = try Wait4(words(UInt(UInt32.max) | above, 0x1000, 3 | above, 0x2000))
    #expect(four.pid == -1 && four.status.rawValue == 0x1000 && four.options == 3 && four.usage.rawValue == 0x2000)
    let six = try Wait6(words(2 | above, UInt.max, 1, 16, 2, 3))
    #expect(six.kind == 2 && six.id == -1 && six.status.rawValue == 1 && six.options == 16)
    #expect(six.usage.rawValue == 2 && six.info.rawValue == 3)
}

@Test func processNumbersAreInts() throws {
    #expect(try Getpgid(words(above | 7)).pid == 7)
    #expect(try Getsid(words(UInt.max)).pid == -1)
    let set = try Setpgid(words(above | 3, above | 4))
    #expect(set.pid == 3 && set.group == 4)
    #expect(try Getlogin(words(1, 6)).length == 6)
    #expect(try Getlogin(words(1, 34)).length == 33)
    #expect(try Getlogin(words(1, UInt.max)).length == 33)
}

@Test func procctlRefusesANumberThatNoProcessHas() throws {
    #expect(errno(Procctl.self, words(0, 100000, 4)) == .ESRCH)
    #expect(errno(Procctl.self, words(0, UInt.max, 4)) == .ESRCH)
    #expect(errno(Procctl.self, words(0, 99999, 4)) == nil)
    #expect(errno(Procctl.self, words(2, 100000, 4)) == nil)
    let call = try Procctl(words(0, 5, above | 6, 0x3000))
    #expect(call.kind == 0 && call.id == 5 && call.command == 6 && call.data == 0x3000)
}

@Test func signalNumbersArePassedAsTheyAre() throws {
    let kill = try Kill(words(UInt.max, above | 30))
    #expect(kill.pid == -1 && kill.number == 30)
    let plain = try Sigqueue(words(5, above | 30, 0x1234))
    #expect(plain.pid == 5 && plain.number == 30 && !plain.isThread && plain.value == 0x1234)
    let thread = try Sigqueue(words(5, 0x8000_001f, UInt.max))
    #expect(thread.isThread && thread.number == 31 && thread.value == UInt64.max)
    #expect(try ThrKill(words(UInt.max, 9)).thread == -1)
    let two = try ThrKill2(words(above | 4, 100_000_0000, 15))
    #expect(two.pid == 4 && two.thread == 100_000_0000 && two.number == 15)
}

@Test func signalCallsTakeTheirArguments() throws {
    let action = try Sigaction(words(above | 30, 1, 2))
    #expect(action.number == 30 && action.new.rawValue == 1 && action.old.rawValue == 2)
    let mask = try Sigprocmask(words(3, 4, 5))
    #expect(mask.how == 3 && mask.new.rawValue == 4 && mask.old.rawValue == 5)
    #expect(try Sigpending(words(6)).set.rawValue == 6)
    #expect(try Sigsuspend(words(7)).mask.rawValue == 7)
    #expect(try Sigaltstack(words(8, 9)).old.rawValue == 9)
    #expect(try Sigreturn(words(10)).context == 10)
    #expect(try Sigwait(words(11, 12)).number.rawValue == 12)
    #expect(try Sigwaitinfo(words(13, 14)).info.rawValue == 14)
    #expect(try Sigtimedwait(words(15, 16, 17)).timeout.rawValue == 17)
}

@Test func sigfastblockHasThreeCommands() throws {
    for command: UInt in 0..<6 {
        #expect(errno(Sigfastblock.self, words(command)) == (command >= 1 && command <= 3 ? nil : .EINVAL))
    }
    #expect(try Sigfastblock(words(above | 1, 0x10)).word == 0x10)
}

@Test func minusOneKeepsAnIdentity() throws {
    let two = try Setreuid(words(UInt.max, 5))
    #expect(two.real == nil && two.effective == 5)
    let groups = try Setregid(words(6, 0xffff_ffff))
    #expect(groups.real == 6 && groups.effective == nil)
    let users = try Setresuid(words(UInt.max, UInt.max, 7))
    #expect(users.real == nil && users.effective == nil && users.saved == 7)
    let three = try Setresgid(words(1, 2, 3))
    #expect(three.real == 1 && three.effective == 2 && three.saved == 3)
    #expect(try Setuid(words(above | 9)).id == 9)
    #expect(try Seteuid(words(9)).id == 9)
    #expect(try Setgid(words(10)).id == 10)
    #expect(try Setegid(words(11)).id == 11)
    #expect(try Getresuid(words(1, 2, 3)).saved.rawValue == 3)
    #expect(try Getresgid(words(1, 2, 3)).effective.rawValue == 2)
}

@Test func groupCountsAreBounded() throws {
    #expect(try Setgroups(words(1023, 1)).count == 1023)
    #expect(errno(Setgroups.self, words(1024, 1)) == .EINVAL)
    #expect(errno(Setgroups.self, words(UInt.max, 1)) == .EINVAL)
    #expect(try OldSetgroups(words(1024, 1)).count == 1024)
    #expect(errno(OldSetgroups.self, words(1025, 1)) == .EINVAL)
    #expect(try Getgroups(words(UInt.max, 2)).size == -1)
    #expect(try OldGetgroups(words(3, 2)).list.rawValue == 2)
}

@Test func setcredWantsThisKernelsSize() throws {
    #expect(try Setcred(words(above | 0x7f, 0x100, 48)).flags == 0x7f)
    for size: UInt in [0, 40, 47, 49, UInt.max] { #expect(errno(Setcred.self, words(0, 1, size)) == .EINVAL) }
}

@Test func limitNumbersAreChecked() throws {
    for which: UInt in 0..<20 {
        #expect(errno(Getrlimit.self, words(which)) == (which < 17 ? nil : .EINVAL))
        // After the copy, which the call does.
        #expect(errno(Setrlimit.self, words(which)) == nil)
    }
    for bit in 0..<32 {
        #expect(errno(Getrlimitusage.self, words(1, 1 << bit)) == (bit == 0 ? nil : .EINVAL), "bit \(bit)")
    }
    #expect(try Getrlimitusage(words(1, 1, 2)).isEffective)
    #expect(errno(Getrusage.self, words(2)) == .EINVAL)
    #expect(errno(Getrusage.self, words(UInt(bitPattern: -2))) == .EINVAL)
    #expect(try Getrusage(words(UInt.max, 3)).who == -1)
    let priority = try Setpriority(words(2, 3, UInt.max))
    #expect(priority.which == 2 && priority.who == 3 && priority.priority == -1)
    #expect(try Getpriority(words(above | 1, 2)).which == 1)
}

@Test func threadCallsTakeTheirArguments() throws {
    #expect(try ThrNew(words(1, 104)).count == 104)
    #expect(try ThrNew(words(1, 0)).count == 0)
    #expect(errno(ThrNew.self, words(1, 105)) == .EINVAL)
    #expect(errno(ThrNew.self, words(1, UInt.max)) == .EINVAL)
    #expect(try ThrSetName(words(5, 6)).thread == 5)
    #expect(try ThrSuspend(words(7)).timeout.rawValue == 7)
    #expect(try ThrWake(words(UInt.max)).thread == -1)
}

@Test func umtxOperationsOfTheDesign() throws {
    let expected: [UInt: UmtxOp.Operation] = [
        2: .wait(isShort: false, isPrivate: false), 11: .wait(isShort: true, isPrivate: false),
        15: .wait(isShort: true, isPrivate: true), 3: .wake(isPrivate: false), 16: .wake(isPrivate: true),
        21: .wakeMany,
    ]
    for number: UInt in 2..<29 {
        #expect(try UmtxOp(words(1, number)).operation == expected[number] ?? .notBuilt, "op \(number)")
        #expect(try UmtxOp(words(1, number | 0x8000_0000)).operation == .notBuilt)
        #expect(try UmtxOp(words(1, number | 0x4000_0000)).operation == .notBuilt)
    }
    #expect(errno(UmtxOp.self, words(1, 0)) == .EOPNOTSUPP)
    #expect(errno(UmtxOp.self, words(1, 1)) == .EOPNOTSUPP)
    #expect(errno(UmtxOp.self, words(1, 29)) == .EINVAL)
    let call = try UmtxOp(words(8, 15, 9, 16, 10))
    #expect(call.object == 8 && call.value == 9 && call.size == 16 && call.timeout == 10)
}

@Test func timesBecomeNanoseconds() {
    #expect(nanoseconds(seconds: 2, nanoseconds: 5) == 2_000_000_005)
    #expect(nanoseconds(seconds: -1, nanoseconds: 0) == nil)
    #expect(nanoseconds(seconds: 0, nanoseconds: -1) == nil)
    #expect(nanoseconds(seconds: 0, nanoseconds: 1_000_000_000) == nil)
    #expect(nanoseconds(seconds: Int64.max, nanoseconds: 0) == UInt64.max)
}
