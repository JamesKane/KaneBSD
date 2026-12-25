// SPDX-License-Identifier: BSD-2-Clause
import CFreeBSD
import KernelFoundation
import Security

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

func testSecurity() {
    typealias Kind = Limits.Kind
    // Against FreeBSD's own header.
    let numbers = Kind.count == Int(RLIM_NLIMITS) && Kind.fileSize.rawValue == Int(RLIMIT_FSIZE)
        && Kind.processes.rawValue == Int(RLIMIT_NPROC) && Kind.openFiles.rawValue == Int(RLIMIT_NOFILE)
        && Kind.addressSpace.rawValue == Int(RLIMIT_AS) && Kind.virtualMachines.rawValue == Int(RLIMIT_VMM)
    guard let limits = Ref(Limits { Limits.Limit(current: UInt64($0.rawValue), maximum: Limits.Limit.none) }),
          let root = Ref(Credential.root()) else { return report("credentials and limits", false) }
    var isRight = root.object.user == 0 && !root.object.isInCapabilityMode
    for number in 0..<Kind.count {
        guard let kind = Kind(rawValue: number) else { return report("credentials and limits", false) }
        isRight = isRight && limits.object[kind] == Limits.Limit(current: UInt64(kind.rawValue), maximum: UInt64(Int64.max))
    }
    report("credentials and limits", numbers && isRight)
}
