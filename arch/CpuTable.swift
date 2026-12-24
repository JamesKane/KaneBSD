// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What the hardware calls a CPU: APIC id, MPIDR, or hart id.
public struct HardwareId: Equatable, Sendable {
    public let rawValue: UInt64
    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }
}

/// CPUs by our numbers. Room for 256.
public struct CpuSet: Equatable, Sendable {
    public static var capacity: Int { 256 }
    public private(set) var words: InlineArray<4, UInt64>

    @inline(__always) public init() { words = InlineArray(repeating: 0) }
    public init(words: InlineArray<4, UInt64>) { self.words = words }

    public static func == (left: CpuSet, right: CpuSet) -> Bool {
        for index in 0..<4 where left.words[index] != right.words[index] { return false }
        return true
    }

    public var isEmpty: Bool { words[0] | words[1] | words[2] | words[3] == 0 }
    public var count: Int {
        words[0].nonzeroBitCount + words[1].nonzeroBitCount + words[2].nonzeroBitCount + words[3].nonzeroBitCount
    }

    public func contains(_ cpu: UInt32) -> Bool { words[Int(cpu >> 6)] & 1 << UInt64(cpu & 63) != 0 }
    public mutating func insert(_ cpu: UInt32) { words[Int(cpu >> 6)] |= 1 << UInt64(cpu & 63) }
    public mutating func remove(_ cpu: UInt32) { words[Int(cpu >> 6)] &= ~(1 << UInt64(cpu & 63)) }

    public func forEach(_ body: (UInt32) -> Void) {
        for index in 0..<4 {
            var word = words[index]
            while word != 0 {
                body(UInt32(index * 64 + word.trailingZeroBitCount))
                word &= word - 1
            }
        }
    }
}

/// From our numbers to the hardware's. Each is written before its CPU is asked to start,
/// and never changes after that.
nonisolated(unsafe) private var hardwareIds = InlineArray<256, UInt64>(repeating: 0)

public func hardwareId(of cpu: UInt32) -> HardwareId {
    HardwareId(hardwareIds[Int(cpu)])
}

/// Only while nobody else can name this CPU yet.
@unsafe public func setHardwareId(of cpu: UInt32, to id: HardwareId) {
    hardwareIds[Int(cpu)] = id.rawValue
}
