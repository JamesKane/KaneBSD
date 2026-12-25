// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

/// Who gets a privilege in stock's `priv_check_cred` outside of any jail, as a table: what is
/// not named here is the effective superuser's.
private enum Rule: Equatable {
    case everybody
    /// Everybody while the switch is on, and else as any other.
    case everybodyIf(WritableKeyPath<PrivilegePolicy, Bool>)
    case realSuperuser
    case effectiveSuperuser
}

private let exceptions: [Privilege: Rule] = [
    .PRIV_VM_MLOCK: .everybodyIf(\.unprivilegedMemoryLock),
    .PRIV_VM_MUNLOCK: .everybodyIf(\.unprivilegedMemoryLock),
    .PRIV_MSGBUF: .everybodyIf(\.unprivilegedMessageBuffer),
    .PRIV_DEBUG_UNPRIV: .everybodyIf(\.unprivilegedDebug),
    .PRIV_KMEM_READ: .everybody,
    .PRIV_PROC_MEM_WRITE: .everybody,
    .PRIV_MAXFILES: .realSuperuser,
    .PRIV_MAXPROC: .realSuperuser,
    .PRIV_PROC_LIMIT: .realSuperuser,
]

@Suite struct Privileges {
    @Test func numbersAreStocks() {
        for (privilege, number) in stockPrivileges {
            #expect(privilege.rawValue == number)
        }
        // And the module has no case that the header has not.
        let known = Set(stockPrivileges.map(\.1))
        for number in 0...UInt16(1000) {
            #expect((Privilege(rawValue: number) != nil) == known.contains(number))
        }
        #expect(Privilege.PRIV_NET_SETVLANPCP == .PRIV_NET_SETLANPCP)
    }

    @Test func everyPrivilegeEveryUserEverySwitch() {
        for bits in 0..<16 {
            var policy = PrivilegePolicy()
            policy.superuser = bits & 1 == 0
            policy.unprivilegedMemoryLock = bits & 2 == 0
            policy.unprivilegedMessageBuffer = bits & 4 == 0
            policy.unprivilegedDebug = bits & 8 == 0
            for user: UInt32 in [0, 5] {
                for realUser: UInt32 in [0, 5] {
                    // The saved user and the groups count for nothing.
                    let subject = credential(user: user, group: 0, realUser: realUser, realGroup: 0, savedUser: 0)
                    for (privilege, _) in stockPrivileges {
                        let asEffective = policy.superuser && user == 0
                        let expected = switch exceptions[privilege] ?? .effectiveSuperuser {
                        case .everybody: true
                        case .everybodyIf(let isOn): policy[keyPath: isOn] || asEffective
                        case .realSuperuser: policy.superuser && realUser == 0
                        case .effectiveSuperuser: asEffective
                        }
                        let got = errno { () throws(Errno) in try subject.check(privilege, policy: policy) }
                        #expect(got == (expected ? nil : .EPERM), "\(privilege) \(user) \(realUser) \(bits)")
                    }
                }
            }
        }
    }

    @Test func defaultsAreStocks() {
        let policy = PrivilegePolicy()
        #expect(policy.superuser && policy.unprivilegedMemoryLock)
        #expect(policy.unprivilegedMessageBuffer && policy.unprivilegedDebug)
        let root = Credential.root()
        let other = credential()
        for (privilege, _) in stockPrivileges {
            let rootMay = root.mayUse(privilege)
            let otherMay = other.mayUse(privilege)
            #expect(rootMay)
            #expect(otherMay == [.everybody, .everybodyIf(\.superuser)].contains(exceptions[privilege])
                || isSwitched(privilege))
        }
    }

    private func isSwitched(_ privilege: Privilege) -> Bool {
        if case .everybodyIf = exceptions[privilege] { true } else { false }
    }
}
