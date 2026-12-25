// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Synchronization

// Pipes (docs/lld/vnode-layer.md, Open files). Both ends read and write, as on stock: each
// direction has its ring, its spin lock and its sleepers (`PipeSteps`). The program's pages
// are held by then, so the copies under the lock cannot fault. They are of a page at a time.

/// One direction: what is written to one end and read from the other.
struct PipeDirection: PipeHolder, ~Copyable {
    typealias Threads = KernelWorld

    var pipe: PipeState<KernelWorld>
    var ring: PipeRing
    var waiters: WaitQueue<KernelWorld> { borrow { pipe.readers } }

    /// `ENOMEM`.
    @inline(never) init(pages: Int) throws(Errno) {
        ring = try PipeRing(pages: pages)
        pipe = PipeState(KernelWorld(), capacity: ring.capacity)
    }
}

/// What both ends share. Stock's `struct pipepair`.
struct PipePair: Counted, ~Copyable {
    let references = RefCount()
    let toFirst, toSecond: SpinLock<PipeDirection>
    let owner, group: UInt32
    /// The inode number that `fstat` tells.
    let number: UInt64

    /// Stock gives the second descriptor's direction `BIG_PIPE_SIZE`, the other a page.
    init(owner: UInt32, group: UInt32, number: UInt64) throws(Errno) {
        let large = try PipeDirection(pages: 16), small = try PipeDirection(pages: 1)
        toFirst = SpinLock(large)
        toSecond = SpinLock(small)
        (self.owner, self.group, self.number) = (owner, group, number)
    }
}

private let pipeNumbers = Atomic<UInt64>(0)

/// Copies between the ring and the program's held pages, under the lock, a page at a time.
@inline(never) private func copy(
    _ direction: borrowing SpinLock<PipeDirection>, _ span: PipeSpan, _ data: inout DataMover, isWrite: Bool,
    _ context: inout Sleepable
) {
    var done = 0
    while done < span.count {
        direction.withLock(&context) { value, _ in
            done += value.ring.withRun(span.start + done, span.count - done) { bytes in
                if isWrite { return data.give(&bytes) }
                return data.take(bytes.bytes)
            }
        }
    }
}

/// The body of one end.
struct PipeEnd: FileBody, ~Copyable {
    static var kind: FileKind { .pipe }

    let pair: Ref<PipePair>
    let isFirst: Bool

    // As at `VnodeFile`.
    deinit {}

    borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        if isFirst {
            try read(pair.object.toFirst, &data, transfer, &context)
        } else {
            try read(pair.object.toSecond, &data, transfer, &context)
        }
    }

    private borrowing func read(
        _ direction: borrowing SpinLock<PipeDirection>, _ data: inout DataMover, _ transfer: Transfer,
        _ context: inout Sleepable
    ) throws(Failure) {
        // One more than can be taken, where the program's memory ends early: to learn whether
        // the data reaches there.
        let most = data.remaining + (transfer.isCut ? 1 : 0)
        if most == 0 { return }
        let doNotWait = transfer.mode.contains(.doNotWait)
        guard let span = try beginRead(
            direction, KernelWorld(), most: most, doNotWait: doNotWait, hasSome: transfer.moved > 0, &context
        ) else { return }
        // A bad buffer takes no bytes out, as on stock.
        if span.count > data.remaining {
            endRead(direction, KernelWorld(), consumed: 0, &context)
            throw .errno(.EFAULT)
        }
        copy(direction, span, &data, isWrite: false, &context)
        endRead(direction, KernelWorld(), consumed: span.count, &context)
    }

    borrowing func write(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        if isFirst {
            try write(pair.object.toSecond, &data, transfer, &context)
        } else {
            try write(pair.object.toFirst, &data, transfer, &context)
        }
    }

    /// Until all of it is in the pipe.
    private borrowing func write(
        _ direction: borrowing SpinLock<PipeDirection>, _ data: inout DataMover, _ transfer: Transfer,
        _ context: inout Sleepable
    ) throws(Failure) {
        repeat {
            let most = data.remaining + (transfer.isCut ? 1 : 0)
            if most == 0 {
                if direction.withLock(&context, { value, _ in value.pipe.hasNoReader }) { throw .errno(.EPIPE) }
                return
            }
            // At most `PIPE_BUF` goes in as a whole.
            let rest = transfer.request - transfer.moved - data.moved
            let least = transfer.request <= pipeAtomicBytes ? max(rest, 1) : 1
            guard let span = try beginWrite(
                direction, KernelWorld(), least: least, most: most, doNotWait: transfer.mode.contains(.doNotWait),
                &context
            ) else { throw .errno(.EPIPE) }
            if span.count > data.remaining {
                endWrite(direction, KernelWorld(), written: 0, &context)
                throw .errno(.EFAULT)
            }
            copy(direction, span, &data, isWrite: true, &context)
            endWrite(direction, KernelWorld(), written: span.count, &context)
        } while data.remaining > 0 || transfer.isCut
    }

    /// Stock's `pipe_stat`: the size is what there is to read at this end.
    borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus {
        let size: Int
        if isFirst {
            size = pair.object.toFirst.withLock(&context) { value, _ in value.pipe.bytes }
        } else {
            size = pair.object.toSecond.withLock(&context) { value, _ in value.pipe.bytes }
        }
        return FileStatus(.fifo, mode: 0, links: 0, owner: pair.object.owner, group: pair.object.group,
                          id: pair.object.number, volume: 0, size: UInt64(size), blocks: 0, blockSize: 4096)
    }

    consuming func close(_ context: inout Sleepable) {
        if isFirst {
            closePipe(pair.object.toFirst, KernelWorld(), isReader: true, &context)
            closePipe(pair.object.toSecond, KernelWorld(), isReader: false, &context)
        } else {
            closePipe(pair.object.toSecond, KernelWorld(), isReader: true, &context)
            closePipe(pair.object.toFirst, KernelWorld(), isReader: false, &context)
        }
    }
}

/// The two files of a new pipe. The caller enters both, or ends what it cannot.
@frozen public struct PipeFiles: ~Copyable {
    public var first: Use<File>
    public var second: Use<File>
}

@inline(never) private func makePair(_ caller: borrowing FileCaller) throws(Errno) -> Ref<PipePair> {
    let number = pipeNumbers.wrappingAdd(1, ordering: .relaxed).newValue
    let owner = caller.credential.object.user, group = caller.credential.object.group
    guard let pair = Ref(try PipePair(owner: owner, group: group, number: number)) else { throw .ENOMEM }
    return pair
}

/// `pipe2`, up to the descriptors. `flags` is nothing or `.doNotWait`. `ENOMEM`.
public func makePipe(
    _ flags: OpenMode, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Errno) -> PipeFiles {
    let pair = try makePair(caller)
    let mode = .read | .write | flags
    let first = try File.open(PipeEnd(pair: pair.share(), isFirst: true), mode)
    do throws(Errno) {
        let second = try File.open(PipeEnd(pair: pair, isFirst: false), mode)
        return PipeFiles(first: first, second: second)
    } catch {
        first.end(&context)
        throw error
    }
}
