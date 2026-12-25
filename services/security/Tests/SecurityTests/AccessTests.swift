// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

/// Who the asker is to the file.
private enum Relation: CaseIterable { case owner, group, supplementaryGroup, other }

private struct Node: FileObject, ~Copyable {
    var identity: UInt
    var fileAttributes: FileAttributes
}

/// Each way of access by itself: what the class of the asker has in the mode, or what the
/// superuser gets.
private func model(
    _ wanted: AccessMode, mode: UInt16, isDirectory: Bool, relation: Relation, superuser: Bool
) -> Errno? {
    let digit = switch relation {
    case .owner: Int(mode) / 64
    case .group, .supplementaryGroup: Int(mode) / 8 % 8
    case .other: Int(mode) % 8
    }
    let anyExecute = [Int(mode) / 64, Int(mode) / 8 % 8, Int(mode) % 8].contains { $0 % 2 == 1 }
    var isAllowed = true
    if wanted.contains(.read) { isAllowed = isAllowed && (digit / 4 % 2 == 1 || superuser) }
    if wanted.contains(.write) { isAllowed = isAllowed && (digit / 2 % 2 == 1 || superuser) }
    if wanted.contains(.append) { isAllowed = isAllowed && (digit / 2 % 2 == 1 || superuser) }
    if wanted.contains(.execute) {
        isAllowed = isAllowed && (digit % 2 == 1 || superuser && (isDirectory || anyExecute))
    }
    if wanted.contains(.administer) { isAllowed = isAllowed && (relation == .owner || superuser) }
    if isAllowed { return nil }
    return wanted.contains(.administer) ? .EPERM : .EACCES
}

/// Every set of the five, with `append` only beside `write`, as stock allows.
private let modes: [AccessMode] = (0..<32).map { bits in
    let each: [AccessMode] = [.execute, .write, .read, .administer, .append]
    return each.indices.reduce(AccessMode.none) { bits & (1 << $1) != 0 ? $0 | each[$1] : $0 }
}.filter { !$0.contains(.append) || $0.contains(.write) }

@Suite struct FileAccess {
    @Test func numbersAreStocks() {
        #expect(AccessMode.execute.rawValue == 0o100 && AccessMode.write.rawValue == 0o200)
        #expect(AccessMode.read.rawValue == 0o400 && AccessMode.administer.rawValue == 0o10000)
        #expect(AccessMode.append.rawValue == 0o40000)
    }

    @Test(arguments: [false, true]) func everyModeForEveryone(superuser: Bool) throws {
        let user: UInt32 = superuser ? 0 : 1000
        // Neither the real nor the saved identities count.
        let subject = try Credential(
            user: 0, group: 0, realUser: 0, realGroup: 33, savedUser: 33, savedGroup: 33, isInCapabilityMode: false
        ).settingSupplementaryGroups([20, 30, 40].span).settingAllGroups(real: nil, effective: 10, saved: nil)
            .settingAllUsers(real: nil, effective: user, saved: nil)
        for relation in Relation.allCases {
            let owner: UInt32 = relation == .owner ? user : 33
            let group: UInt32 = switch relation {
            case .group: 10
            case .supplementaryGroup: 30
            case .other: 33
            // The groups do not help an owner, whatever they are.
            case .owner: 10
            }
            for mode in 0...UInt16(0o777) {
                for isDirectory in [false, true] {
                    // Bits above the permissions change nothing.
                    let file = FileAttributes(
                        owner: owner, group: group, mode: mode | (isDirectory ? 0o40000 : 0o104000),
                        isDirectory: isDirectory)
                    for wanted in modes {
                        let expected = model(
                            wanted, mode: mode, isDirectory: isDirectory, relation: relation, superuser: superuser)
                        let got = errno { () throws(Errno) in try checkAccess(wanted, to: file, by: subject) }
                        if got != expected {
                            Issue.record("\(wanted) of \(mode) \(isDirectory) as \(relation): \(String(describing: got))")
                            return
                        }
                    }
                }
            }
        }
    }

    @Test func authorizeGivesATokenForTheObject() throws {
        let other = credential()
        let root = Credential.root()
        for mode: UInt16 in [0, 0o1, 0o4, 0o6, 0o7] {
            let node = Node(identity: 8, fileAttributes: FileAttributes(owner: 1, group: 2, mode: mode, isDirectory: true))
            let second = Node(identity: 16, fileAttributes: node.fileAttributes)
            #expect(errno { () throws(Errno) in _ = try authorize(.search(), other, on: node) }
                == (mode & 1 != 0 ? nil : .EACCES))
            for wanted: AccessMode in [.read, .write, .read | .write, .administer] {
                let expected = errno { () throws(Errno) in try checkAccess(wanted, to: node.fileAttributes, by: other) }
                #expect(errno { () throws(Errno) in _ = try authorize(.access(wanted), other, on: node) } == expected)
            }
            let token = try authorize(.access(.read), root, on: node)
            #expect(token.action.mode == .read)
            let forFirst = token.isFor(node)
            let forSecond = token.isFor(second)
            #expect(forFirst && !forSecond)
        }
    }

    @Test func authorizePrivileges() throws {
        let system = TheSystem()
        for (privilege, _) in stockPrivileges {
            for subject in [0, 1000] as [UInt32] {
                let who = credential(user: subject, realUser: subject)
                let expected = errno { () throws(Errno) in try who.check(privilege) }
                #expect(errno { () throws(Errno) in _ = try authorize(.privilege(privilege), who, on: system) } == expected)
            }
        }
    }
}

@Suite struct StickyDirectories {
    /// Who may take a file of user 1 out of a directory of user 2.
    @Test func onlyTheOwners() {
        for sticky in [false, true] {
            let file = FileAttributes(owner: 1, group: 1, mode: 0o777, isDirectory: false)
            let directory = FileAttributes(owner: 2, group: 2, mode: sticky ? 0o1777 : 0o777, isDirectory: true)
            for user: UInt32 in [0, 1, 2, 3] {
                // The groups do not help.
                let subject = credential(user: user, group: 1)
                let got = errno { () throws(Errno) in try checkRemoval(of: file, from: directory, by: subject) }
                #expect(got == (sticky && user == 3 ? .EPERM : nil), "user \(user), sticky \(sticky)")
            }
        }
    }
}
