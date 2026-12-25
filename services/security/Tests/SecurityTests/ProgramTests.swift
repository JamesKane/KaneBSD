// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

private func program(_ mode: UInt16, owner: UInt32 = 0, group: UInt32 = 5) -> FileAttributes {
    FileAttributes(owner: owner, group: group, mode: mode, isDirectory: false)
}

/// The six after running `file`, and nil when the credential stays.
private func after(_ old: borrowing Credential, _ file: FileAttributes, isHonoured: Bool = true) throws -> Identities? {
    guard let new = try old.running(file, isHonoured: isHonoured) else { return nil }
    return new.identities
}

private func six(_ user: UInt32, _ group: UInt32, saved: UInt32, _ savedGroup: UInt32) -> Identities {
    Identities(user: user, group: group, realUser: 1000, realGroup: 1000, savedUser: saved, savedGroup: savedGroup)
}

@Test func setIDProgramGivesItsIdentity() throws {
    let old = credential()
    #expect(try after(old, program(0o755)) == nil)
    #expect(try after(old, program(0o4755)) == six(0, 1000, saved: 0, 1000))
    #expect(try after(old, program(0o2755)) == six(1000, 5, saved: 1000, 5))
    #expect(try after(old, program(0o6755)) == six(0, 5, saved: 0, 5))
    // One's own.
    #expect(try after(old, program(0o6755, owner: 1000, group: 1000)) == nil)
    #expect(old.takesIdentity(running: program(0o6755, owner: 1000, group: 1000), isHonoured: true) == false)
    #expect(old.takesIdentity(running: program(0o4755), isHonoured: true) == true)
}

@Test func setIDIsNotAlwaysHonoured() throws {
    let old = credential()
    #expect(try after(old, program(0o6755), isHonoured: false) == nil)
    #expect(old.isOther(running: program(0o6755)) == true)
    #expect(old.takesIdentity(running: program(0o6755), isHonoured: false) == false)
    let confined = credential(capabilityMode: true)
    #expect(try after(confined, program(0o6755)) == nil)
    #expect(confined.takesIdentity(running: program(0o6755), isHonoured: true) == false)
}

@Test func everyProgramSavesTheEffectiveIdentity() throws {
    let old = credential(savedUser: 0, savedGroup: 0)
    #expect(try after(old, program(0o755)) == six(1000, 1000, saved: 1000, 1000))
    #expect(try after(old, program(0o6755), isHonoured: false) == six(1000, 1000, saved: 1000, 1000))
    let confined = credential(savedUser: 0, capabilityMode: true)
    guard let new = try confined.running(program(0o4755), isHonoured: true) else {
        Issue.record("the saved user stayed")
        return
    }
    #expect(new.isInCapabilityMode == true)
    #expect(new.identities == six(1000, 1000, saved: 1000, 1000))
}

@Test func accessAsksAsWhoStartedIt() throws {
    let same = try credential(savedUser: 0).actingAsReal()
    #expect((same == nil) == true)
    let list: [UInt32] = [7, 9]
    let old = try credential(user: 0, group: 0, savedUser: 0).settingSupplementaryGroups(list.span)
    guard let real = try old.actingAsReal(), let byGroup = try credential(group: 5).actingAsReal() else {
        Issue.record("the effective identities stayed")
        return
    }
    #expect(real.identities == six(1000, 1000, saved: 0, 1000))
    #expect(real.isSupplementaryMember(of: 9) == true)
    #expect(byGroup.group == 1000)
}
