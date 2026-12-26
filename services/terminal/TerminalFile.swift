// SPDX-License-Identifier: BSD-2-Clause
import Core
import DevFs
import KernelFoundation
import Processes
import Security
import Signals
import Vfs

// An open file on a terminal, and the names by which `devfs` publishes terminals.

/// The body of the file. `generation` of the terminal's hang-ups at its open says whether it
/// is still alive.
struct TerminalFile: FileBody, ~Copyable {
    static var kind: FileKind { .vnode }
    let vnode: Use<Vnode>
    let tty: Ref<Tty>
    let revocations: UInt64

    // As `VnodeFile`'s.
    deinit {}

    var isSeekable: Bool { true }
    var deviceNumber: UInt64 { tty.object.number }
    borrowing func vnodeUse() -> Use<Vnode>? { vnode.share() }

    fileprivate var isDead: Bool { tty.object.revocations != revocations }

    borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        // Stock's dead terminal reads as at its end.
        if isDead {
            transfer.isDone = true
            return
        }
        var step = TtyRead(wanted: data.remaining, moved: transfer.moved)
        // What the whole call wants: a line may go on into the next part.
        if transfer.request > transfer.moved { step.wanted = transfer.request - transfer.moved }
        var buffer = InlineArray<128, UInt8>(repeating: 0)
        while data.remaining > 0 {
            if try readStep(&step, limit: data.remaining, &buffer, &data, transfer.mode.contains(.doNotWait), &context) {
                transfer.isDone = true
                return
            }
        }
    }

    /// True when the `read` is done.
    @inline(never) private borrowing func readStep(
        _ step: inout TtyRead, limit: Int, _ buffer: inout InlineArray<128, UInt8>, _ data: inout DataMover,
        _ doNotWait: Bool, _ context: inout Sleepable
    ) throws(Failure) -> Bool {
        let generation = try tty.object.awaitForeground(.terminalInput, &context)
        let clock = TtyClock(now: platform.value.now(), tenth: platform.value.frequency / 10)
        let beyond = step.wanted - min(step.wanted, limit)
        step.wanted -= beyond
        defer { step.wanted += beyond }
        let result = try ttyRead(tty.object.state, KernelWorld(), &step, generation: generation,
                                 revocations: revocations, doNotWait: doNotWait, clock: clock, into: &buffer, &context)
        var count = 0, isDone = false
        switch result {
        case .more(let moved): count = moved
        case .done(let moved): (count, isDone) = (moved, true)
        case .again: return false
        }
        if count > 0 {
            let elements = buffer.span
            _ = data.take(elements.bytes.extracting(0..<count))
            // Room may let a held character in.
            tty.object.kick(&context)
        }
        return isDone
    }

    borrowing func write(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        if isDead { throw .errno(.ENXIO) }
        if tty.object.attributes(&context).local & LocalFlag.stopBackgroundWriters != 0 {
            _ = try tty.object.awaitForeground(.terminalOutput, &context)
        }
        let doNotWait = transfer.mode.contains(.doNotWait)
        let owns = try ttyBeginWrite(tty.object.state, KernelWorld(), doNotWait: doNotWait, &context)
        defer { if owns { ttyEndWrite(tty.object.state, KernelWorld(), &context) } }
        var chunk = InlineArray<256, UInt8>(repeating: 0)
        while data.remaining > 0 {
            try writeChunk(&chunk, &data, doNotWait, &context)
        }
    }

    @inline(never) private borrowing func writeChunk(
        _ chunk: inout InlineArray<256, UInt8>, _ data: inout DataMover, _ doNotWait: Bool, _ context: inout Sleepable
    ) throws(Failure) {
        var elements = chunk.mutableSpan
        var bytes = elements.mutableBytes
        let count = data.give(&bytes)
        var at = 0
        do throws(Failure) {
            while at < count {
                let taken = try ttyWrite(tty.object.state, KernelWorld(), bytes.bytes.extracting(at..<count),
                                         revocations: revocations, doNotWait: doNotWait, &context)
                at += taken
                tty.object.kick(&context)
            }
        } catch {
            // What did not get to the queue has not been written.
            data.putBack(count - at)
            throw error
        }
    }

    borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus {
        try statusOfNode(vnode, &context)
    }

    borrowing func truncate(to size: UInt64, _ transfer: Transfer, _ context: inout Sleepable) throws(Failure) {}

    consuming func close(_ context: inout Sleepable) {
        tty.object.removeOpen(&context)
        let last = vnode.share()
        _ = consume self
        last.end(&context)
    }
}

/// The terminal that `file` is open on, for who decodes its `ioctl`s.
public func terminal(of file: borrowing Use<File>, _ context: inout Sleepable) -> Ref<Tty>? {
    // Stock's revoked file is no terminal any more. Only a `TerminalFile` has a number.
    if file.object.deviceNumber == 0 || file[bodyAs: TerminalFile.self].isDead { return nil }
    return terminal(numbered: file.object.deviceNumber, &context)
}

/// Opens the terminal `number` on the node `vnode`, whose use becomes the file's.
private func openTerminal(
    _ number: UInt64, _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    guard let tty = terminal(numbered: number, &context) else {
        vnode.end(&context)
        throw .errno(.ENXIO)
    }
    var isPrivileged = true
    do throws(Errno) {
        _ = try authorize(UsePrivilege(.PRIV_TTY_EXCLUSIVE), caller.credential.object, on: TheSystem())
    } catch {
        isPrivileged = false
    }
    let revocations: UInt64
    do throws(Errno) {
        revocations = try tty.object.addOpen(isPrivileged: isPrivileged, &context)
    } catch {
        vnode.end(&context)
        throw .errno(error)
    }
    // A body that cannot be made into a file ends without `close`.
    let kept = tty.share()
    do throws(Failure) {
        let body = TerminalFile(vnode: vnode.share(), tty: tty, revocations: revocations)
        return try openDeviceFile(vnode, body, mode, &context)
    } catch {
        kept.object.removeOpen(&context)
        throw error
    }
}

/// `/dev/tty`: the controlling terminal of who opens it, `ENXIO` without one.
private func openControlling(
    _ number: UInt64, _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    var controlling: UInt64 = 0
    if let found = callingProcess(&context) { controlling = controllingTerminal(of: found, &context) }
    if controlling == 0 {
        vnode.end(&context)
        throw .errno(.ENXIO)
    }
    return try openTerminal(controlling, vnode, mode, caller, &context)
}

private func terminalNode(_ number: UInt64) -> DevfsKind {
    .device(DeviceOpener(number: number, isTerminal: true) { (number, vnode, mode, caller, context) throws(Failure) in
        try openTerminal(number, vnode, mode, caller, &context)
    })
}

/// `/dev/tty`, once.
public func publishControllingTerminal(_ context: inout Sleepable) throws(Errno) {
    try publishDevice("tty", .device(DeviceOpener(number: 0) { (number, vnode, mode, caller, context) throws(Failure) in
        try openControlling(number, vnode, mode, caller, &context)
    }), mode: 0o666, &context)
}

/// Publishes a terminal under `name`, with stock's mode and owner of a serial line.
public func publishTerminal(
    _ name: StaticString, _ tty: borrowing Ref<Tty>, _ context: inout Sleepable
) throws(Errno) {
    try publishDevice(name, terminalNode(tty.object.number), mode: 0o600, &context)
}
