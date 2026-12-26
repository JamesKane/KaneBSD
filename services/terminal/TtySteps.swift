// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// The sleeping and waking of a terminal: stock's waits of `tty.c` and `tty_ttydisc.c`
// around the discipline. Written against a world, so that the model checker runs it. What
// needs the process tree (job control) is the caller's, which is called with the terminal's
// lock not held.

public struct TtyState<W: ExecWorld>: ~Copyable, Waitable {
    public var discipline: Discipline
    /// Those who wait for input.
    public let waiters: WaitQueue<W>
    /// Those who wait for room for output, for their turn to write, for the output to be
    /// gone, and to be in the foreground.
    let writers, turn, drainers, background: WaitQueue<W>
    /// Grows with each change of the foreground group: who has asked before it asks again.
    public private(set) var generation: UInt64 = 0
    /// Grows when the session's leader exits: the files that were open then are dead, as
    /// stock's `revoke` leaves them.
    public private(set) var revocations: UInt64 = 0
    /// One `write` at a time, so that they are not mixed.
    var isWriting = false
    /// The transmitter has taken bytes that are not out yet.
    var isSending = false
    /// A writer found the queue full.
    var isFull = false
    /// How many files are open on it, and whether no other may be (`TIOCEXCL`).
    public var opens = 0
    public var isExclusive = false

    public init(_ world: W, _ discipline: consuming Discipline) {
        self.discipline = discipline
        waiters = WaitQueue(world)
        writers = WaitQueue(world)
        turn = WaitQueue(world)
        drainers = WaitQueue(world)
        background = WaitQueue(world)
    }

    /// The foreground group, or the terminal's session, has changed.
    public mutating func foregroundChanged(_ world: W, _ spinning: inout Spinning) {
        generation &+= 1
        waiters.wakeAll(world, &spinning)
        background.wakeAll(world, &spinning)
    }

    /// The session's leader has exited.
    public mutating func hangUp(_ world: W, _ spinning: inout Spinning) {
        revocations &+= 1
        discipline.setStopped(false)
        generation &+= 1
        waiters.wakeAll(world, &spinning)
        writers.wakeAll(world, &spinning)
        turn.wakeAll(world, &spinning)
        drainers.wakeAll(world, &spinning)
        background.wakeAll(world, &spinning)
    }

    /// The input queue has been emptied, or a setting has changed what a reader waits for.
    public mutating func wakeReaders(_ world: W, _ spinning: inout Spinning) { waiters.wakeAll(world, &spinning) }

    /// The output queue has been emptied.
    public mutating func outputFlushed(_ world: W, _ spinning: inout Spinning) {
        isFull = false
        writers.wakeAll(world, &spinning)
        if !isSending { drainers.wakeAll(world, &spinning) }
    }
}

/// The time, as far as `VTIME` and a drain need it: the kernel's counter.
public struct TtyClock: BitwiseCopyable {
    public let now: UInt64
    /// A tenth of a second.
    public let tenth: UInt64
    public init(now: UInt64, tenth: UInt64) {
        self.now = now
        self.tenth = tenth
    }
}

private func failure(_ end: WaitEnd) -> Failure {
    switch end {
    case .interrupted(let restart): .interrupted(restart: restart)
    case .timedOut: panic("a wait without a deadline has timed out")
    }
}

/// How one `read` stands, over the parts that the layer above lends.
public struct TtyRead: BitwiseCopyable {
    /// What the whole call still wants, and how much it has.
    public var wanted: Int
    public var moved: Int
    public var deadline: UInt64? = nil
    public init(wanted: Int, moved: Int) {
        self.wanted = wanted
        self.moved = moved
    }
}

/// What one step of a `read` came to.
public enum TtyReadStep: Equatable, BitwiseCopyable, Sendable {
    /// `count` bytes are in the buffer, and there may be more: another step.
    case more(Int)
    /// `count` bytes are in the buffer, and the call is done.
    case done(Int)
    /// The foreground has changed: ask again before going on.
    case again
}

private enum Looked: BitwiseCopyable {
    case step(TtyReadStep)
    case wouldBlock
    case startTimer
}

/// One step of a `read`: what there is, into `into`, which has 128 bytes, or a wait for it.
/// `generation` is the state's before the caller asked whether it may read, and `revocations`
/// the one at the file's open. `read.wanted` is above 0.
public func ttyRead<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ read: inout TtyRead, generation: UInt64, revocations: UInt64, doNotWait: Bool,
    clock: TtyClock, into: inout InlineArray<128, UInt8>, _ context: inout Sleepable
) throws(Failure) -> TtyReadStep where L.Value == TtyState<W> {
    let asked = read
    let looked: Looked
    do throws(WaitEnd) {
        looked = try Exec(world).wait(
            lock, &context, reason: waitReason("ttyin"), deadline: asked.deadline, endsFor: .signals
        ) { state, spinning -> Looked? in
            if state.revocations != revocations { return .step(.done(0)) }
            if state.generation != generation { return .step(.again) }
            // The timer of `VTIME`: from the start with `VMIN` 0, else from the first byte.
            let discipline = state.discipline.time
            if !state.discipline.isCanonical && discipline > 0 && asked.deadline == nil
                && (state.discipline.minimum == 0 || asked.moved > 0) {
                return .startTimer
            }
            var elements = into.mutableSpan
            var bytes = elements.mutableBytes
            let pass = state.discipline.readPass(asked.wanted, moved: asked.moved, into: &bytes)
            // Room may let input in again, and `VSTART` may have to be sent.
            if pass != .wait { state.discipline.readEnded() }
            switch pass {
            case .done(let count): return .step(.done(count))
            case .full(let count): return .step(.more(count))
            case .more(let count): return .step(.more(count))
            case .wait: return doNotWait ? .wouldBlock : nil
            }
        }
    } catch {
        // The time of `VTIME` is over: what has come is the answer.
        if error == .timedOut { return .done(0) }
        throw failure(error)
    }
    switch looked {
    case .step(let step):
        switch step {
        case .more(let count), .done(let count):
            read.moved += count
            read.wanted -= count
        case .again: break
        }
        return step
    case .wouldBlock: throw .errno(.EWOULDBLOCK)
    case .startTimer:
        read.deadline = clock.now &+ clock.tenth &* UInt64(underLock(lock, &context) { state, _ in state.discipline.time })
        return .more(0)
    }
}

/// Runs `body` under the lock. (`Vfs` has its own; this module is run by the model checker
/// without it.)
private func underLock<L: WaitLock & ~Copyable, R>(
    _ lock: borrowing L, _ context: inout Sleepable, _ body: (inout L.Value, inout Spinning) -> R
) -> R {
    var result: R? = nil
    _ = lock.locked(&context, next: { _, _ in }) { value, spinning in
        result = body(&value, &spinning)
        return false
    }
    return result!
}

/// Takes the turn to write: one writer at a time, as stock's `TF_BUSY_OUT`. A writer that
/// does not wait passes by. False: it has no turn to give back.
public func ttyBeginWrite<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, doNotWait: Bool, _ context: inout Sleepable
) throws(Failure) -> Bool where L.Value == TtyState<W> {
    if doNotWait { return false }
    do throws(WaitEnd) {
        _ = try Exec(world).wait(
            lock, list: { state, use in use(state.turn) }, &context, reason: waitReason("ttyout"), deadline: nil,
            endsFor: .signals
        ) { state, _ -> Bool? in
            if state.isWriting { return nil }
            state.isWriting = true
            return true
        }
    } catch {
        throw failure(error)
    }
    return true
}

public func ttyEndWrite<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ context: inout Sleepable
) where L.Value == TtyState<W> {
    underLock(lock, &context) { state, spinning in
        state.isWriting = false
        _ = state.turn.wakeOne(world, &spinning)
    }
}

/// Puts what there is room for of `bytes` on the output queue, and returns how much that was.
/// With none of it taken, waits for room. 0 is also the answer when the queue took a part
/// before: the caller kicks the transmitter after each call, and calls again for the rest.
public func ttyWrite<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ bytes: RawSpan, revocations: UInt64, doNotWait: Bool,
    _ context: inout Sleepable
) throws(Failure) -> Int where L.Value == TtyState<W> {
    var taken = -1
    var isDead = false
    underLock(lock, &context) { state, _ in
        if state.revocations != revocations {
            isDead = true
            return
        }
        taken = state.discipline.write(bytes)
        if taken < bytes.byteCount { state.isFull = true }
    }
    if isDead { throw .errno(.ENXIO) }
    if taken > 0 || bytes.byteCount == 0 { return max(taken, 0) }
    if doNotWait { throw .errno(.EWOULDBLOCK) }
    do throws(WaitEnd) {
        _ = try Exec(world).wait(
            lock, list: { state, use in use(state.writers) }, &context, reason: waitReason("ttyout"), deadline: nil,
            endsFor: .signals
        ) { state, _ -> Bool? in
            !state.isFull || state.revocations != revocations ? true : nil
        }
    } catch {
        throw failure(error)
    }
    return 0
}

/// Waits until the foreground has changed from `generation`: who was sent `SIGTTIN` or
/// `SIGTTOU` and goes on asks again then.
public func ttyWaitForeground<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, generation: UInt64, _ context: inout Sleepable
) throws(Failure) where L.Value == TtyState<W> {
    do throws(WaitEnd) {
        _ = try Exec(world).wait(
            lock, list: { state, use in use(state.background) }, &context, reason: waitReason("ttybg"), deadline: nil,
            endsFor: .signals
        ) { state, _ -> Bool? in state.generation != generation ? true : nil }
    } catch {
        throw failure(error)
    }
}

/// Waits until all output has gone. `EWOULDBLOCK` at `deadline`.
public func ttyDrain<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, deadline: UInt64?, revocations: UInt64, endsFor: EndsFor, _ context: inout Sleepable
) throws(Failure) where L.Value == TtyState<W> {
    do throws(WaitEnd) {
        _ = try Exec(world).wait(
            lock, list: { state, use in use(state.drainers) }, &context, reason: waitReason("ttydrn"),
            deadline: deadline, endsFor: endsFor
        ) { state, _ -> Bool? in
            (state.discipline.outputCount == 0 && !state.isSending) || state.revocations != revocations ? true : nil
        }
    } catch {
        if error == .timedOut { throw .errno(.EWOULDBLOCK) }
        throw failure(error)
    }
}

/// One character from the line, and who it wakes. The signal that it raised, if any, is
/// the caller's to post once the lock is let go.
public func ttyReceive<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ byte: UInt8, _ context: inout Sleepable
) -> (received: Received, signal: Signal?) where L.Value == TtyState<W> {
    var received = Received.taken
    var signal: Signal? = nil
    underLock(lock, &context) { state, spinning in
        let before = state.discipline.outputCount
        received = state.discipline.receive(byte)
        signal = state.discipline.signal
        state.discipline.signal = nil
        state.waiters.wakeAll(world, &spinning)
        // `^C` empties the output queue, and `^O` too.
        if state.discipline.outputCount < before { state.outputFlushed(world, &spinning) }
    }
    return (received, signal)
}

/// The length of the longest start of the first `count` bytes that does not end inside a
/// character of UTF-8, an escape sequence or `\r\n`, so that what another writes to the same
/// line in between tears none of them apart. `count` itself when there is no such start.
private func wholeLength(_ discipline: borrowing Discipline, _ count: Int) -> Int {
    if count >= discipline.outputCount { return count }
    var length = count
    // The next byte goes on a character, or a line's end.
    while length > 0 && (discipline.outputByte(length) & 0xc0 == 0x80 || (discipline.outputByte(length) == 10
                         && discipline.outputByte(length - 1) == 13)) {
        length -= 1
    }
    var back = length - 1
    while back >= 0 && back >= length - 16 {
        if discipline.outputByte(back) == 0x1b {
            // `ESC [`, parameters, and a final byte from `@` to `~`.
            var at = back + 2
            while at < length && !(discipline.outputByte(at) >= 0x40 && discipline.outputByte(at) <= 0x7e) { at += 1 }
            if at >= length { length = back }
            break
        }
        back -= 1
    }
    return length > 0 ? length : count
}

/// Takes the next bytes for the transmitter. 0 when there are none, or `^S` has stopped the
/// output. `ttySent` follows each that is not 0.
public func ttyTakeOutput<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, into: inout InlineArray<32, UInt8>, _ context: inout Sleepable
) -> Int where L.Value == TtyState<W> {
    var count = 0
    underLock(lock, &context) { state, spinning in
        if state.discipline.isStopped || state.discipline.outputCount == 0 { return }
        count = wholeLength(state.discipline, min(into.count, state.discipline.outputCount))
        for index in 0..<count { into[index] = state.discipline.outputByte(index) }
        state.discipline.removeOutput(count)
        state.isSending = true
        if state.isFull && state.discipline.outputHasRoomAgain {
            state.isFull = false
            state.writers.wakeAll(world, &spinning)
        }
    }
    return count
}

/// The bytes that `ttyTakeOutput` gave are out.
public func ttySent<L: WaitLock & ~Copyable, W: ExecWorld>(
    _ lock: borrowing L, _ world: W, _ context: inout Sleepable
) where L.Value == TtyState<W> {
    underLock(lock, &context) { state, spinning in
        state.isSending = false
        if state.discipline.outputCount == 0 { state.drainers.wakeAll(world, &spinning) }
    }
}
