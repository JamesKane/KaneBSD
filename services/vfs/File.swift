// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Synchronization

/// Stock's `DTYPE_` numbers.
public enum FileKind: UInt8, BitwiseCopyable, Sendable {
    case vnode = 1, socket, pipe, fifo, kqueue
    case messageQueue = 7, sharedMemory, semaphore, terminal, device, process
}

/// What a file is open for. It may change (`fcntl`), except for `read`, `write` and `run`.
public struct OpenMode: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static var read: OpenMode { OpenMode(rawValue: 1) }
    public static var write: OpenMode { OpenMode(rawValue: 2) }
    /// `O_EXEC`, and `O_SEARCH` for a directory.
    public static var run: OpenMode { OpenMode(rawValue: 4) }
    public static var append: OpenMode { OpenMode(rawValue: 8) }
    public static var doNotWait: OpenMode { OpenMode(rawValue: 16) }
    /// `O_SYNC` and `O_DSYNC`.
    public static var synchronise: OpenMode { OpenMode(rawValue: 32) }
    public static var synchroniseData: OpenMode { OpenMode(rawValue: 64) }
    /// `O_ASYNC`: signals when there is something to read.
    public static var signals: OpenMode { OpenMode(rawValue: 128) }
    /// `O_DIRECT`
    public static var direct: OpenMode { OpenMode(rawValue: 256) }

    static var fixed: OpenMode { .read | .write | .run }
}

/// One `read` or `write`, or a part of one.
public struct Transfer: BitwiseCopyable, Sendable {
    /// Where in the file, for a file that has offsets. After an append, where it began.
    public var offset: UInt64
    public var mode: OpenMode
    /// `RLIMIT_FSIZE`: a regular file does not grow past it.
    public var sizeLimit: UInt64
    /// How many bytes the whole call is for, and how many of them were moved before this part.
    public var request = 0
    public var moved = 0
    /// The program's memory ends before what the call asks for: the data that is lent is all
    /// that can be moved, and who has more for it, or wants more of it, throws `EFAULT`.
    public var isCut = false
    /// A body sets it when the call is done although there is room left, as a terminal's
    /// `read` is at the end of a line. No further part is asked for.
    public var isDone = false
    public init(offset: UInt64, mode: OpenMode, sizeLimit: UInt64) {
        self.offset = offset
        self.mode = mode
        self.sizeLimit = sizeLimit
    }
}

/// What a file does, by its kind. Whatever one leaves out has stock's answer. It may be used
/// by several threads at once.
public protocol FileBody: ~Copyable {
    static var kind: FileKind { get }
    /// Whether `read` and `write` begin at the file's offset and move it.
    var hasOffset: Bool { get }
    /// Whether `lseek`, `pread` and `pwrite` are allowed. A device allows them, although its
    /// `read` and `write` do not hold the offset.
    var isSeekable: Bool { get }
    /// Which device it is a file of, for the device's module to know it again. 0 for none.
    var deviceNumber: UInt64 { get }
    /// The vnode that it is on, if it is on one.
    borrowing func vnodeUse() -> Use<Vnode>?
    borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure)
    borrowing func write(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure)
    /// `ioctl`. The data is the kernel's copy, of the size that the code states.
    borrowing func control(_ code: ControlCode, _ data: inout MutableRawSpan, _ context: inout Sleepable) throws(Failure)
    borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus
    borrowing func truncate(to size: UInt64, _ transfer: Transfer, _ context: inout Sleepable) throws(Failure)
    /// After the last use, with the context of whoever ended it.
    consuming func close(_ context: inout Sleepable)
}

extension FileBody where Self: ~Copyable {
    public var hasOffset: Bool { false }
    public var isSeekable: Bool { hasOffset }
    public var deviceNumber: UInt64 { 0 }
    public borrowing func vnodeUse() -> Use<Vnode>? { nil }
    public borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        throw .errno(.EOPNOTSUPP)
    }
    public borrowing func write(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        throw .errno(.EOPNOTSUPP)
    }
    public borrowing func control(
        _ code: ControlCode, _ data: inout MutableRawSpan, _ context: inout Sleepable
    ) throws(Failure) { throw .errno(.ENOTTY) }
    public borrowing func truncate(to size: UInt64, _ transfer: Transfer, _ context: inout Sleepable) throws(Failure) {
        throw .errno(.EINVAL)
    }
}

/// The functions of one kind of file, without its type.
struct FileFunctions: BitwiseCopyable {
    let read: Method<Use<File>, DataMover, Transfer, Void, Failure>
    let write: Method<Use<File>, DataMover, Transfer, Void, Failure>
    let control: Method<Use<File>, MutableRawSpan, ControlCode, Void, Failure>
    let status: Method<Use<File>, Void, Void, FileStatus, Failure>
    let truncate: Method<Use<File>, UInt64, Transfer, Void, Failure>
    let close: Method<Ref<File>, Void, Void, Void, Never>
    let vnode: LookMethod<Use<File>, Void, Use<Vnode>?, Never>

    init<B: FileBody & ~Copyable>(_: B.Type) {
        read = Method { (file, data, transfer, context) throws(Failure) in
            try file[bodyAs: B.self].read(&data, &transfer, &context)
        }
        write = Method { (file, data, transfer, context) throws(Failure) in
            try file[bodyAs: B.self].write(&data, &transfer, &context)
        }
        control = Method { (file, data, code, context) throws(Failure) in
            try file[bodyAs: B.self].control(code, &data, &context)
        }
        status = Method { (file, _, _, context) throws(Failure) in try file[bodyAs: B.self].status(&context) }
        truncate = Method { (file, size, transfer, context) throws(Failure) in
            try file[bodyAs: B.self].truncate(to: size, transfer, &context)
        }
        close = Method { file, _, _, context in file.takeBody().take(as: B.self).close(&context) }
        vnode = LookMethod { file, _ in file[bodyAs: B.self].vnodeUse() }
    }
}

/// An open file, stock's `struct file`: `dup`, `fork` and passing it on share it.
public struct File: ~Copyable, Bodied {
    public let references = RefCount()
    public let uses = UseCount()
    public let body: Body
    public let kind: FileKind
    public let hasOffset: Bool
    public let isSeekable: Bool
    public let deviceNumber: UInt64
    public let position = PositionGate()
    fileprivate let functions: FileFunctions
    private let modeWord: Atomic<UInt32>
    private let ending = SpinLock(())

    private init<B: FileBody & ~Copyable>(_ body: consuming B, _ mode: OpenMode) throws(Errno) {
        kind = B.kind
        hasOffset = body.hasOffset
        isSeekable = body.isSeekable
        deviceNumber = body.deviceNumber
        functions = FileFunctions(B.self)
        modeWord = Atomic(mode.rawValue)
        self.body = Body(try Erased(body))
    }

    /// `ENOMEM`, and then the body has ended without its `close`.
    public static func open<B: FileBody & ~Copyable>(_ body: consuming B, _ mode: OpenMode) throws(Errno) -> Use<File> {
        guard let file = Ref(try File(body, mode)) else { throw .ENOMEM }
        return Use(new: file)
    }

    // Relaxed: nothing else is learnt from the mode.
    public var mode: OpenMode { OpenMode(rawValue: modeWord.load(ordering: .relaxed)) }

    /// `F_SETFL`. What the file was opened for stays.
    public borrowing func setMode(_ new: OpenMode) {
        let kept = mode & .fixed
        modeWord.store(new.rawValue & ~OpenMode.fixed.rawValue | kept.rawValue, ordering: .relaxed)
    }

    public static func giveBackLast(_ file: consuming Ref<File>, _ context: inout Sleepable) {
        let isLast = file.object.ending.withLock(&context) { _, spinning in file.object.uses.giveBack(&spinning) }
        if !isLast { return }
        var nothing: Void = (), more: Void = ()
        file.object.functions.close(file, &nothing, &more, &context)
    }
}

// What one does with an open file. A use is needed, since without one the file may be closed.
extension Use where Object == File {
    /// `EBADF` if it is not open for that. `DataMover.moved` says how much there was.
    public borrowing func read(
        _ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable
    ) throws(Failure) {
        if !object.mode.contains(.read) { throw .errno(.EBADF) }
        try object.functions.read(self, &data, &transfer, &context)
    }
    public borrowing func write(
        _ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable
    ) throws(Failure) {
        if !object.mode.contains(.write) { throw .errno(.EBADF) }
        try object.functions.write(self, &data, &transfer, &context)
    }
    /// Another use of the vnode, for `openat`, `fchdir` and their like. Nil for a file that is
    /// on none.
    public borrowing func vnodeUse() -> Use<Vnode>? { object.functions.vnode(self, ()) }
    public borrowing func control(
        _ code: ControlCode, _ data: inout MutableRawSpan, _ context: inout Sleepable
    ) throws(Failure) {
        var code = code
        try object.functions.control(self, &data, &code, &context)
    }
    public borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus {
        var nothing: Void = (), more: Void = ()
        return try object.functions.status(self, &nothing, &more, &context)
    }
    /// `EINVAL`, as stock, if it is not open for writing.
    public borrowing func truncate(to size: UInt64, _ transfer: Transfer, _ context: inout Sleepable) throws(Failure) {
        if !object.mode.contains(.write) { throw .errno(.EINVAL) }
        var size = size, transfer = transfer
        try object.functions.truncate(self, &size, &transfer, &context)
    }
}

/// The offset of an open file, for one thread at a time.
public struct PositionGate: ~Copyable {
    private struct State: Waitable, ~Copyable {
        var offset: UInt64 = 0
        var isTaken = false
        let waiters = WaitList()
    }
    private let state = SpinLock(State())

    public init() {}

    /// Lends the offset, and has the others wait: from the look at it to its change, so that
    /// two reads never get the same bytes. The wait ends for nothing else, as on stock.
    public borrowing func withOffset<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout UInt64, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        var offset = take(&context)
        defer {
            state.withLock(&context) { state, spinning in
                state.offset = offset
                state.isTaken = false
                _ = state.waiters.wakeOne(&spinning)
            }
        }
        return try body(&offset, &context)
    }

    private borrowing func take(_ context: inout Sleepable) -> UInt64 {
        do throws(Errno) {
            return try state.wait(&context, reason: "offset", deadline: nil) { state, _ in
                if state.isTaken { return nil }
                state.isTaken = true
                return state.offset
            }
        } catch {
            panic("a wait without a deadline timed out")
        }
    }
}
