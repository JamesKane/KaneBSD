// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

/// Real, effective and saved.
private struct Three: Equatable {
    var real, effective, saved: UInt32
    var all: [UInt32] { [real, effective, saved] }
}

/// What a call on three identities does, said apart from the module's code: nil is `EPERM`.
private enum Call {
    case set(UInt32), setEffective(UInt32), setTwo(UInt32?, UInt32?), setThree(UInt32?, UInt32?, UInt32?)

    func model(_ old: Three, superuser: Bool) -> Three? {
        var new = old
        switch self {
        case .set(let id):
            guard superuser || old.all.contains(id) else { return nil }
            if superuser || id == old.effective { return Three(real: id, effective: id, saved: id) }
            new.effective = id
        case .setEffective(let id):
            guard superuser || id == old.real || id == old.saved else { return nil }
            new.effective = id
        case .setTwo(let real, let effective):
            let realMay = real.map { [old.real, old.saved].contains($0) } ?? true
            let effectiveMay = effective.map { old.all.contains($0) } ?? true
            guard superuser || (realMay && effectiveMay) else { return nil }
            new.real = real ?? old.real
            new.effective = effective ?? old.effective
            if real != nil || new.effective != new.real { new.saved = new.effective }
        case .setThree(let real, let effective, let saved):
            guard superuser || [real, effective, saved].allSatisfy({ $0.map(old.all.contains) ?? true }) else {
                return nil
            }
            new = Three(real: real ?? old.real, effective: effective ?? old.effective, saved: saved ?? old.saved)
        }
        return new
    }
}

/// Every call with every argument among these, and for those that take several, -1 too.
private func calls(_ values: [UInt32]) -> [Call] {
    let optional: [UInt32?] = [nil] + values
    var calls: [Call] = values.flatMap { [.set($0), .setEffective($0)] }
    for real in optional {
        for effective in optional {
            calls.append(.setTwo(real, effective))
            for saved in optional { calls.append(.setThree(real, effective, saved)) }
        }
    }
    return calls
}

private func triples(_ values: [UInt32]) -> [Three] {
    values.flatMap { real in
        values.flatMap { effective in values.map { Three(real: real, effective: effective, saved: $0) } }
    }
}

@Suite struct IdentityChanges {
    @Test func users() throws {
        let values: [UInt32] = [0, 1, 2, 3, .max - 1]
        for old in triples([0, 1, 2]) {
            let before = credential(
                user: old.effective, group: 7, realUser: old.real, realGroup: 8, savedUser: old.saved, savedGroup: 9,
                capabilityMode: old.real == 1)
            for call in calls(values) {
                let expected = call.model(old, superuser: old.effective == 0)
                do throws(Errno) {
                    let after: Credential = switch call {
                    case .set(let id): try before.settingUser(id)
                    case .setEffective(let id): try before.settingEffectiveUser(id)
                    case .setTwo(let real, let effective):
                        try before.settingRealAndEffectiveUser(real: real, effective: effective)
                    case .setThree(let real, let effective, let saved):
                        try before.settingAllUsers(real: real, effective: effective, saved: saved)
                    }
                    let got = Three(real: after.realUser, effective: after.user, saved: after.savedUser)
                    #expect(got == expected, "\(call) from \(old)")
                    #expect(after.group == 7 && after.realGroup == 8 && after.savedGroup == 9)
                    #expect(after.isInCapabilityMode == (old.real == 1))
                    let same = after.hasSameIdentities(as: before)
                    #expect(same == (got == old))
                } catch {
                    #expect(expected == nil && error == .EPERM, "\(call) from \(old)")
                }
            }
        }
    }

    /// The privilege is the effective user's, so the groups that are changed do not decide.
    @Test func groups() throws {
        let values: [UInt32] = [0, 1, 2, 3]
        for old in triples([0, 1, 2]) {
            for user: UInt32 in [0, 5] {
                let before = credential(
                    user: user, group: old.effective, realUser: 6, realGroup: old.real, savedUser: 7,
                    savedGroup: old.saved)
                for call in calls(values) {
                    let expected = call.model(old, superuser: user == 0)
                    do throws(Errno) {
                        let after: Credential = switch call {
                        case .set(let id): try before.settingGroup(id)
                        case .setEffective(let id): try before.settingEffectiveGroup(id)
                        case .setTwo(let real, let effective):
                            try before.settingRealAndEffectiveGroup(real: real, effective: effective)
                        case .setThree(let real, let effective, let saved):
                            try before.settingAllGroups(real: real, effective: effective, saved: saved)
                        }
                        let got = Three(real: after.realGroup, effective: after.group, saved: after.savedGroup)
                        #expect(got == expected, "\(call) from \(old), user \(user)")
                        #expect(after.user == user && after.realUser == 6 && after.savedUser == 7)
                    } catch {
                        #expect(expected == nil && error == .EPERM, "\(call) from \(old), user \(user)")
                    }
                }
            }
        }
    }
}

@Suite struct SupplementaryGroups {
    /// Every list of up to four of five values, so every order and repeat.
    private var lists: [[UInt32]] {
        var all: [[UInt32]] = [[]]
        var last: [[UInt32]] = [[]]
        for _ in 0..<4 {
            last = last.flatMap { list in [0, 1, 5, 9, UInt32.max].map { list + [$0] } }
            all += last
        }
        return all
    }

    @Test func areSortedAndOnce() throws {
        let root = Credential.root()
        for list in lists {
            let new = try root.settingSupplementaryGroups(list.span)
            let expected = Set(list).sorted()
            #expect(supplementary(new) == expected)
            #expect(new.group == 0)
            for wanted: UInt32 in [0, 1, 2, 5, 9, 10, .max] {
                let isSupplementary = new.isSupplementaryMember(of: wanted)
                #expect(isSupplementary == expected.contains(wanted))
                let isMember = new.isMember(of: wanted)
                #expect(isMember == (wanted == 0 || expected.contains(wanted)))
            }
        }
    }

    @Test func oldCallTakesTheFirstAsEffective() throws {
        let before = credential(user: 0, group: 3)
        for list in lists {
            let new = try before.settingGroupsWithEffectiveFirst(list.span)
            #expect(new.group == list.first ?? 3)
            #expect(supplementary(new) == Set(list.dropFirst()).sorted())
            #expect(new.realGroup == 1000 && new.savedGroup == 1000)
        }
    }

    @Test func manyInAnyOrder() throws {
        let root = Credential.root()
        var generator = SystemRandomNumberGenerator()
        for count in [13, 14, 100, 1022, 1023] {
            let random = (0..<count).map { _ in UInt32.random(in: 0..<600, using: &generator) }
            for list in [random, Array(random.sorted().reversed()), random.sorted()] {
                let new = try root.settingSupplementaryGroups(list.span)
                #expect(supplementary(new) == Set(list).sorted())
            }
        }
    }

    /// The forms for a list that is too long for a stack do what the others do.
    @Test func aListInATableIsTheSame() throws {
        let before = credential(user: 0, group: 3)
        for list in lists {
            var table = try Table<UInt32>(capacity: list.count)
            for group in list { try table.append(group) }
            let new = try before.settingSupplementaryGroups(table)
            #expect(supplementary(new) == Set(list).sorted())
            #expect(new.group == 3)
            let old = try before.settingGroupsWithEffectiveFirst(table)
            #expect(old.group == list.first ?? 3)
            #expect(supplementary(old) == Set(list.dropFirst()).sorted())
        }
    }

    /// The limit comes before the privilege, as stock's check of the size does.
    @Test func limitAndPrivilege() {
        #expect(Credential.maximumGroups == 1023)
        for user: UInt32 in [0, 1] {
            let before = credential(user: user)
            for count in [0, 1022, 1023, 1024, 1025] {
                let list = [UInt32](repeating: 4, count: count)
                let plain: Errno? = count > 1023 ? .EINVAL : user == 0 ? nil : .EPERM
                #expect(errno { () throws(Errno) in _ = try before.settingSupplementaryGroups(list.span) } == plain)
                let old: Errno? = count > 1024 ? .EINVAL : user == 0 ? nil : .EPERM
                #expect(errno { () throws(Errno) in _ = try before.settingGroupsWithEffectiveFirst(list.span) } == old)
            }
        }
    }

    @Test func capabilityModeKeepsTheRest() throws {
        let before = try credential(user: 0, group: 2, realUser: 3).settingSupplementaryGroups([8, 4].span)
        #expect(before.isInCapabilityMode == false)
        let after = try before.enteringCapabilityMode()
        let same = after.hasSameIdentities(as: before)
        #expect(after.isInCapabilityMode && same && supplementary(after) == [4, 8])
        let again = try after.enteringCapabilityMode()
        let changed = try again.settingUser(3)
        #expect(again.isInCapabilityMode && changed.isInCapabilityMode && supplementary(changed) == [4, 8])
    }

    /// Whichever allocation fails, the answer is `ENOMEM`, nothing stays behind, and the old
    /// credential is as it was.
    @Test func noMemory() throws {
        let memory = Memory()
        try Memory.$current.withValue(memory) {
            let before = try Credential.root().settingSupplementaryGroups([2, 1].span)
            let held = memory.held.load(ordering: .relaxed)
            #expect(held > 0)
            var failures = 0
            for allowed in 0..<8 {
                memory.left.store(allowed, ordering: .relaxed)
                let results = [
                    errno { () throws(Errno) in _ = try before.settingUser(4) },
                    errno { () throws(Errno) in _ = try before.enteringCapabilityMode() },
                    errno { () throws(Errno) in _ = try before.settingSupplementaryGroups([3].span) },
                    errno { () throws(Errno) in _ = try before.settingGroupsWithEffectiveFirst([3, 4].span) },
                ]
                for result in results where result != nil {
                    #expect(result == .ENOMEM)
                    failures += 1
                }
                #expect(memory.held.load(ordering: .relaxed) == held)
                #expect(supplementary(before) == [1, 2] && before.user == 0)
            }
            #expect(failures > 0)
        }
        #expect(memory.held.load(ordering: .relaxed) == 0)
    }
}
