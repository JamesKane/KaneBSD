// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a process may use: stock's `plimit`. Like a credential, it never changes once made:
/// `setrlimit` makes another.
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

    /// What the kernel starts with, which follows from the machine and the loader's tunables.
    public struct StartingValues: BitwiseCopyable, Sendable {
        /// `kern.maxfiles` and `kern.maxproc`.
        public var openFiles, processes: UInt64
        /// `kern.dfldsiz` and `kern.maxdsiz`.
        public var dataDefault, dataMaximum: UInt64
        /// `kern.dflssiz` and `kern.maxssiz`.
        public var stackDefault, stackMaximum: UInt64
        /// The bytes of memory that are free at boot.
        public var pageableMemory: UInt64
        public init(
            openFiles: UInt64, processes: UInt64, dataDefault: UInt64, dataMaximum: UInt64, stackDefault: UInt64,
            stackMaximum: UInt64, pageableMemory: UInt64
        ) {
            self.openFiles = openFiles
            self.processes = processes
            self.dataDefault = dataDefault
            self.dataMaximum = dataMaximum
            self.stackDefault = stackDefault
            self.stackMaximum = stackMaximum
            self.pageableMemory = pageableMemory
        }
    }

    /// What no process gets more of, the superuser's neither.
    public struct Ceilings: BitwiseCopyable, Sendable {
        /// `kern.maxdsiz`, `kern.maxssiz`, `kern.maxfilesperproc` and `kern.maxprocperuid`.
        public var data, stack, openFiles, processes: UInt64
        public init(data: UInt64, stack: UInt64, openFiles: UInt64, processes: UInt64) {
            self.data = data
            self.stack = stack
            self.openFiles = openFiles
            self.processes = processes
        }
    }

    public let references = RefCount()
    private let limits: InlineArray<17, Limit>

    /// `limit` is asked for each kind once.
    public init(_ limit: (Kind) -> Limit) {
        limits = InlineArray { limit(Kind(rawValue: $0)!) }
    }

    private init(_ limits: InlineArray<17, Limit>) { self.limits = limits }

    /// Those of the first process.
    public init(starting values: StartingValues) {
        self.init { kind in
            switch kind {
            case .openFiles: Limit(current: values.openFiles, maximum: values.openFiles)
            case .processes: Limit(current: values.processes, maximum: values.processes)
            case .data: Limit(current: values.dataDefault, maximum: values.dataMaximum)
            case .stack: Limit(current: values.stackDefault, maximum: values.stackMaximum)
            case .residentSet: Limit(current: values.pageableMemory, maximum: values.pageableMemory)
            case .lockedMemory: Limit(current: values.pageableMemory / 3, maximum: values.pageableMemory)
            default: Limit(current: Limit.none, maximum: Limit.none)
            }
        }
    }

    public subscript(_ kind: Kind) -> Limit { limits[kind.rawValue] }

    /// These with `wanted` for `kind`, by the rules of `setrlimit`. `EPERM` for whoever has no
    /// privilege and asks for more than the maximum. What is above a ceiling becomes the
    /// ceiling, without an error.
    public borrowing func setting(
        _ kind: Kind, to wanted: Limit, by credential: borrowing Credential, ceilings: Ceilings
    ) throws(Errno) -> Limits {
        // Stock's numbers are signed, and it takes a negative one for no limit.
        var new = Limit(current: min(wanted.current, Limit.none), maximum: min(wanted.maximum, Limit.none))
        let old = self[kind]
        if new.current > old.maximum || new.maximum > old.maximum { try credential.check(.PRIV_PROC_SETRLIMIT) }
        new.current = min(new.current, new.maximum)
        switch kind {
        case .data: new = new.clipped(to: ceilings.data)
        case .stack: new = new.clipped(to: ceilings.stack)
        case .openFiles: new = new.clipped(to: ceilings.openFiles)
        case .processes:
            new = new.clipped(to: ceilings.processes)
            new = Limit(current: max(new.current, 1), maximum: max(new.maximum, 1))
        default: break
        }
        var limits = self.limits
        limits[kind.rawValue] = new
        return Limits(limits)
    }
}

extension Limits.Limit {
    fileprivate func clipped(to ceiling: UInt64) -> Limits.Limit {
        Limits.Limit(current: min(current, ceiling), maximum: min(maximum, ceiling))
    }
}
