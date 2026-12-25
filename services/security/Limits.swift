// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a process may use: stock's `plimit`. Like a credential, it never changes once made.
public struct Limits: Counted, ~Copyable {
    /// The numbers are FreeBSD's (`RLIMIT_CPU` and its sisters).
    public enum Kind: Int, Sendable {
        case cpuTime, fileSize, data, stack, core, residentSet, lockedMemory, processes, openFiles, socketBuffers
        case addressSpace, terminals, swap, kqueues, sharedUmtx, pipeBuffers, virtualMachines
        public static var count: Int { 17 }
    }

    public struct Limit: Equatable, Sendable {
        /// What holds now.
        public var current: UInt64
        /// How far the process may raise `current` itself.
        public var maximum: UInt64
        public init(current: UInt64, maximum: UInt64) {
            self.current = current
            self.maximum = maximum
        }
        /// `RLIM_INFINITY`.
        public static var none: UInt64 { UInt64(Int64.max) }
    }

    public let references = RefCount()
    private let limits: InlineArray<17, Limit>

    /// `limit` is asked for each kind once.
    public init(_ limit: (Kind) -> Limit) {
        limits = InlineArray { limit(Kind(rawValue: $0)!) }
    }

    public subscript(_ kind: Kind) -> Limit { limits[kind.rawValue] }
}
