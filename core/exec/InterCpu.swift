// SPDX-License-Identifier: BSD-2-Clause

/// What one CPU asks of another by an interrupt. Each is a bit, since what is sent twice
/// before it is handled is handled once.
public enum InterCpu: UInt8, Sendable {
    case reschedule = 1
    case shootDown = 2
    case timers = 4
    case stop = 8
}

public struct InterCpuSet: Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public func contains(_ kind: InterCpu) -> Bool { rawValue & kind.rawValue != 0 }
}
