// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

/// A number that a program knows an open file by.
public struct Descriptor: Equatable, BitwiseCopyable, Sendable {
    public let rawValue: Int32
    public init(_ rawValue: Int32) { self.rawValue = rawValue }
}

/// One descriptor. `cap_ioctls_limit` and `cap_fcntls_limit` add their lists in "Files and
/// descriptors".
struct Slot: ~Copyable {
    var file: Use<File>
    var closesOnExec = false
    var closesOnFork = false
    var rights = CapabilityRights.all

    init(_ file: consuming Use<File>) { self.file = file }
}

/// The open files of a process: stock's `filedesc`. Processes share it after `rfork`. Its last
/// use closes them all.
public struct DescriptorTable: ~Copyable, Used {
    struct Slots: ~Copyable {
        /// Nil: no file. A larger table takes the place of this one.
        var table: Table<Slot?>
        /// No descriptor below it is free.
        var firstFree = 0
    }

    public let references = RefCount()
    public let uses = UseCount()
    let slots: SpinLock<Slots>

    /// An empty one. `ENOMEM`.
    public init() throws(Errno) { slots = SpinLock(Slots(table: try Table(capacity: 0))) }

    /// The job "Files and descriptors" writes it, and the look-up, growing, copying, `dup` and
    /// `close`.
    public static func giveBackLast(_ table: consuming Ref<DescriptorTable>, _ context: inout Sleepable) {
        _ = table.leak()
        panic("the end of a descriptor table is not built")
    }
}

/// Who calls the file layer. A thread's `Caller` has one.
public struct FileCaller: ~Copyable {
    /// What the call began with.
    public var credential: Ref<Credential>
    public var limits: Ref<Limits>
    public var files: Use<DescriptorTable>
    public var directories: Use<Directories>

    public init(
        _ credential: consuming Ref<Credential>, _ limits: consuming Ref<Limits>, _ files: consuming Use<DescriptorTable>,
        _ directories: consuming Use<Directories>
    ) {
        self.credential = credential
        self.limits = limits
        self.files = files
        self.directories = directories
    }
}
