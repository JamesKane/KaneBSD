// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Security

private typealias Limit = Limits.Limit

private let infinity = UInt64(Int64.max)
private let kinds = (0..<Limits.Kind.count).map { Limits.Kind(rawValue: $0)! }
private let ceilings = Limits.Ceilings(data: 100, stack: 90, openFiles: 80, processes: 70)

/// Stock's `kern_proc_setrlimit`, as a table of ceilings and the floor of one. Nil is `EPERM`.
private func model(_ kind: Limits.Kind, old: Limit, wanted: Limit, superuser: Bool) -> Limit? {
    func unsigned(_ value: UInt64) -> UInt64 { Int64(bitPattern: value) < 0 ? infinity : value }
    var current = unsigned(wanted.current)
    let maximum = unsigned(wanted.maximum)
    if !superuser && max(current, maximum) > old.maximum { return nil }
    current = min(current, maximum)
    let ceiling: [Limits.Kind: UInt64] = [.data: 100, .stack: 90, .openFiles: 80, .processes: 70]
    let floor: UInt64 = kind == .processes ? 1 : 0
    func clip(_ value: UInt64) -> UInt64 { max(min(value, ceiling[kind] ?? infinity), floor) }
    return Limit(current: clip(current), maximum: clip(maximum))
}

@Suite struct ResourceLimits {
    @Test func setting() throws {
        let values: [UInt64] = [0, 1, 50, 75, 85, 95, 200, infinity, infinity + 1, .max]
        let root = Credential.root()
        // Privilege is the effective user's.
        let other = credential(realUser: 0, savedUser: 0)
        for kind in kinds {
            for oldMaximum: UInt64 in [0, 50, 75, 200, infinity] {
                let old = Limit(current: oldMaximum / 2, maximum: oldMaximum)
                let limits = Limits { _ in old }
                for current in values {
                    for maximum in values {
                        let wanted = Limit(current: current, maximum: maximum)
                        for superuser in [false, true] {
                            let expected = model(kind, old: old, wanted: wanted, superuser: superuser)
                            do throws(Errno) {
                                let new = superuser
                                    ? try limits.setting(kind, to: wanted, by: root, ceilings: ceilings)
                                    : try limits.setting(kind, to: wanted, by: other, ceilings: ceilings)
                                #expect(new[kind] == expected, "\(kind) from \(old) to \(wanted)")
                                for another in kinds where another != kind { #expect(new[another] == old) }
                            } catch {
                                #expect(expected == nil && error == .EPERM, "\(kind) from \(old) to \(wanted)")
                            }
                            #expect(limits[kind] == old)
                        }
                    }
                }
            }
        }
    }

    @Test func startingValues() {
        let limits = Limits(starting: Limits.StartingValues(
            openFiles: 11, processes: 12, dataDefault: 13, dataMaximum: 14, stackDefault: 15, stackMaximum: 16,
            pageableMemory: 3000))
        let expected: [Limits.Kind: Limit] = [
            .openFiles: Limit(current: 11, maximum: 11), .processes: Limit(current: 12, maximum: 12),
            .data: Limit(current: 13, maximum: 14), .stack: Limit(current: 15, maximum: 16),
            .residentSet: Limit(current: 3000, maximum: 3000), .lockedMemory: Limit(current: 1000, maximum: 3000),
        ]
        for kind in kinds {
            #expect(limits[kind] == expected[kind] ?? Limit(current: infinity, maximum: infinity))
        }
    }
}
