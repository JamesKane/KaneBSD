// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The sleeping and waking of one direction of a pipe (docs/lld/vnode-layer.md, Open files),
// without its bytes. Written against a world, so that the model checker runs it.
//
// One reader or one writer at a time has the buffer, as with stock's `pipelock`: from the
// look at how much there is, or room for, to the change of it. It holds the program's pages
// meanwhile, and a bad buffer then changes nothing. Nobody sleeps for data or for room while
// he has the buffer.

public struct PipeState<W: ExecWorld>: ~Copyable {
    /// Those who wait to read, and those who wait to write.
    public let readers, writers: WaitQueue<W>
    /// Where in the ring the next byte to read is, and how many there are.
    let start, count: W.Plain
    /// Somebody has the buffer.
    let isTaken: W.Plain
    let isReaderGone, isWriterGone: W.Plain
    public let capacity: Int

    public init(_ world: W, capacity: Int) {
        readers = WaitQueue(world)
        writers = WaitQueue(world)
        start = world.makePlain("pipe start", 0)
        count = world.makePlain("pipe count", 0)
        isTaken = world.makePlain("pipe taken", 0)
        isReaderGone = world.makePlain("pipe no reader", 0)
        isWriterGone = world.makePlain("pipe no writer", 0)
        self.capacity = capacity
    }

    public var bytes: Int { Int(count.load()) }
    public var hasNoReader: Bool { isReaderGone.load() != 0 }

    borrowing func wakeBoth(_ world: W, _ spinning: inout Spinning) {
        readers.wakeAll(world, &spinning)
        writers.wakeAll(world, &spinning)
    }
}

/// What a pipe's spin lock guards. Its `waiters` are the pipe's readers.
public protocol PipeHolder: Waitable, ~Copyable {
    var pipe: PipeState<Threads> { borrow mutate }
}

/// A part of the ring that the holder of the buffer may read, or write.
public struct PipeSpan: Equatable, BitwiseCopyable, Sendable {
    public let start: Int
    public let count: Int
}

/// Stock's `PIPE_BUF`: a write of at most this much is not mixed with others.
public var pipeAtomicBytes: Int { 512 }

private enum Began: BitwiseCopyable {
    case span(PipeSpan)
    case end
    case wouldBlock
}

private func failure(_ end: WaitEnd) -> Failure {
    switch end {
    case .interrupted(let restart): .interrupted(restart: restart)
    case .timedOut: panic("a wait without a deadline has timed out")
    }
}

/// Waits for bytes, and takes the buffer. At most `most` of them, which is above 0. Nil at
/// the end: none, and no writer is left. `EAGAIN` with `doNotWait`. With `hasSome` the reader
/// has bytes already, and nil means that no more are to be had without waiting.
public func beginRead<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, most: Int, doNotWait: Bool, hasSome: Bool, _ context: inout Sleepable
) throws(Failure) -> PipeSpan? where L.Value: PipeHolder & ~Copyable, L.Value.Threads == W {
    let began: Began
    do throws(WaitEnd) {
        began = try Exec(world).wait(
            lock, &context, reason: waitReason("piperd"), deadline: nil, endsFor: .signals
        ) { value, _ -> Began? in
            if value.pipe.isTaken.load() != 0 { return hasSome ? .wouldBlock : nil }
            let count = value.pipe.bytes
            if count > 0 {
                value.pipe.isTaken.store(1)
                return .span(PipeSpan(start: Int(value.pipe.start.load()), count: min(count, most)))
            }
            if value.pipe.isWriterGone.load() != 0 { return .end }
            return doNotWait || hasSome ? .wouldBlock : nil
        }
    } catch {
        throw failure(error)
    }
    switch began {
    case .span(let span): return span
    case .end: return nil
    case .wouldBlock:
        if hasSome { return nil }
        throw .errno(.EWOULDBLOCK)
    }
}

/// Gives the buffer back, without the first `consumed` bytes of the span.
public func endRead<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, consumed: Int, _ context: inout Sleepable
) where L.Value: PipeHolder & ~Copyable, L.Value.Threads == W {
    underLock(lock, &context) { value, spinning in
        precondition(consumed <= value.pipe.bytes)
        let left = value.pipe.bytes - consumed
        value.pipe.start.store(left == 0 ? 0 : (value.pipe.start.load() + UInt64(consumed)) % UInt64(value.pipe.capacity))
        value.pipe.count.store(UInt64(left))
        value.pipe.isTaken.store(0)
        value.pipe.wakeBoth(world, &spinning)
    }
}

/// Waits for room for `least` bytes, and takes the buffer: at most `most` of them. Nil when no
/// reader is left. `EAGAIN` with `doNotWait`.
public func beginWrite<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, least: Int, most: Int, doNotWait: Bool, _ context: inout Sleepable
) throws(Failure) -> PipeSpan? where L.Value: PipeHolder & ~Copyable, L.Value.Threads == W {
    let began: Began
    do throws(WaitEnd) {
        began = try Exec(world).wait(
            lock, list: { value, use in use(value.pipe.writers) }, &context, reason: waitReason("pipewr"),
            deadline: nil, endsFor: .signals
        ) { value, _ -> Began? in
            if value.pipe.isReaderGone.load() != 0 { return .end }
            if value.pipe.isTaken.load() != 0 { return nil }
            let count = value.pipe.bytes
            let room = value.pipe.capacity - count
            if room >= least {
                value.pipe.isTaken.store(1)
                let start = (Int(value.pipe.start.load()) + count) % value.pipe.capacity
                return .span(PipeSpan(start: start, count: min(room, most)))
            }
            return doNotWait ? .wouldBlock : nil
        }
    } catch {
        throw failure(error)
    }
    switch began {
    case .span(let span): return span
    case .end: return nil
    case .wouldBlock: throw .errno(.EWOULDBLOCK)
    }
}

/// Gives the buffer back, with the first `written` bytes of the span.
public func endWrite<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, written: Int, _ context: inout Sleepable
) where L.Value: PipeHolder & ~Copyable, L.Value.Threads == W {
    underLock(lock, &context) { value, spinning in
        precondition(value.pipe.bytes + written <= value.pipe.capacity)
        value.pipe.count.store(UInt64(value.pipe.bytes + written))
        value.pipe.isTaken.store(0)
        value.pipe.wakeBoth(world, &spinning)
    }
}

/// The last close of the end that reads, or of the one that writes: the others are woken.
public func closePipe<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, isReader: Bool, _ context: inout Sleepable
) where L.Value: PipeHolder & ~Copyable, L.Value.Threads == W {
    underLock(lock, &context) { value, spinning in
        if isReader { value.pipe.isReaderGone.store(1) } else { value.pipe.isWriterGone.store(1) }
        value.pipe.wakeBoth(world, &spinning)
    }
}
