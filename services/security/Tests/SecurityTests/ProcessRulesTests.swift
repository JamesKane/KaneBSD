// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

private func other(
    _ target: borrowing Credential, changed: Bool = false, sameSession: Bool = false, itself: Bool = false
) -> OtherProcess {
    OtherProcess(identity: 1, of: target, hasChangedIdentity: changed, isSameSession: sameSession, isItself: itself)
}

private func refusal(
    _ number: Int32, _ subject: borrowing Credential, _ target: OtherProcess, _ policy: ProcessPolicy = ProcessPolicy()
) -> Errno? {
    do throws(Errno) {
        try SendSignal(number).check(subject, on: target, policy)
        return nil
    } catch {
        return error
    }
}

@Suite struct ProcessRules {
    /// `p_cansched`: one's own process, a user who is the other's real user by either identity,
    /// or the privilege.
    @Test func schedulingNeedsTheRealUser() {
        func refusal(_ subject: borrowing Credential, _ target: OtherProcess) -> Errno? {
            do throws(Errno) {
                try ScheduleProcess().check(subject, on: target, ProcessPolicy())
                return nil
            } catch {
                return error
            }
        }
        let target = credential(user: 9, realUser: 6, savedUser: 9)
        #expect(refusal(credential(user: 6, realUser: 5, savedUser: 5), other(target)) == nil)
        #expect(refusal(credential(user: 5, realUser: 6, savedUser: 5), other(target)) == nil)
        #expect(refusal(credential(user: 9, realUser: 9, savedUser: 9), other(target)) == .EPERM)
        #expect(refusal(credential(user: 9, realUser: 9, savedUser: 9), other(target, itself: true)) == nil)
        #expect(refusal(credential(user: 0, realUser: 0, savedUser: 0), other(target)) == nil)
    }

    /// `cr_cansignal`'s rule of identities, as stock has it, for every pair of two users.
    @Test func signalsNeedOneOfFourIdentities() {
        let users: [UInt32] = [0, 5, 6]
        for user in users {
            for realUser in users {
                for targetReal in users {
                    for targetSaved in users {
                        for targetEffective in users {
                            let subject = credential(user: user, realUser: realUser, savedUser: 7)
                            let target = credential(user: targetEffective, realUser: targetReal, savedUser: targetSaved)
                            let shares = [targetReal, targetSaved].contains(user)
                                || [targetReal, targetSaved].contains(realUser)
                            let expected: Errno? = shares || user == 0 ? nil : .EPERM
                            #expect(refusal(15, subject, other(target)) == expected)
                        }
                    }
                }
            }
        }
    }

    @Test func aProcessSignalsItselfAndContinuesItsSession() {
        let subject = credential(user: 5, realUser: 5, savedUser: 5)
        let target = credential(user: 6, realUser: 6, savedUser: 6)
        #expect(refusal(9, subject, other(target, itself: true)) == nil)
        #expect(refusal(19, subject, other(target, sameSession: true)) == nil)
        #expect(refusal(19, subject, other(target)) == .EPERM)
        #expect(refusal(9, subject, other(target, sameSession: true)) == .EPERM)
        #expect(refusal(0, subject, other(target)) == .EPERM)
    }

    /// A process that has changed its identity takes few signals from others.
    @Test func changedIdentityTakesFewSignals() {
        let same = credential(user: 5, realUser: 5, savedUser: 5)
        let target = credential(user: 5, realUser: 5, savedUser: 5)
        let allowed: Set<Int32> = [0, 1, 2, 9, 14, 15, 17, 18, 21, 22, 30, 31]
        for number: Int32 in 0...128 {
            #expect(refusal(number, same, other(target, changed: true)) == (allowed.contains(number) ? nil : .EPERM))
            #expect(refusal(number, same, other(target)) == nil)
        }
        let root = credential(user: 0, realUser: 0, savedUser: 0)
        #expect(refusal(11, root, other(target, changed: true)) == nil)
        var free = ProcessPolicy()
        free.conservativeSignals = false
        #expect(refusal(11, same, other(target, changed: true), free) == nil)
    }

    @Test func whatIsNotSeenIsNotThere() {
        var policy = ProcessPolicy()
        policy.seesOtherUsers = false
        let subject = credential(user: 5, realUser: 5, savedUser: 5)
        let target = credential(user: 6, realUser: 6, savedUser: 6)
        #expect(refusal(15, subject, other(target), policy) == .ESRCH)
        #expect(throws: Errno.ESRCH) { try SeeProcess().check(subject, on: other(target), policy) }
        #expect(throws: Never.self) { try SeeProcess().check(subject, on: other(target), ProcessPolicy()) }
        #expect(throws: Never.self) { try SeeProcess().check(subject, on: other(target, itself: true), policy) }
        policy = ProcessPolicy()
        policy.seesOtherGroups = false
        let apart = credential(user: 5, group: 7, realUser: 5, realGroup: 7, savedUser: 5)
        #expect(refusal(15, apart, other(credential(realUser: 5, realGroup: 8)), policy) == .ESRCH)
    }
}
