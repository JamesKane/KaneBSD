// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Synchronization
import Vfs

// A terminal as the kernel has it: the discipline under its lock (rank 30), and what
// `tty.c` does around it. A signal is posted only once the lock is let go. The session that
// it controls is kept here; which terminal a session has, and its foreground group, the tree
// keeps (`Processes`), so both are changed in one hold of the tree's lock.
//
// `ioctl`'s numbers and structures are L6's to decode: here are typed functions.

/// Who is calling, as far as a terminal asks. A kernel's thread is nobody: then there is no
/// job control.
public struct TerminalCaller: ~Copyable {
    public let process: Ref<Process>
    /// The thread's signal mask.
    public let blocked: SignalSet
    public init(_ process: consuming Ref<Process>, blocked: SignalSet) {
        self.process = process
        self.blocked = blocked
    }
}

/// Says who the running thread is.
public typealias TerminalCallerLook = @convention(thin) (inout Sleepable) -> TerminalCaller?

/// What a terminal can do that has a transmitter: there is output to send.
public typealias TerminalKick = @convention(thin) (inout Sleepable) -> Void

/// The most terminals there are at one time.
var mostTerminals: Int { 8 }

private struct Terminals: ~Copyable {
    var all: Table<Ref<Tty>?>
    var caller: TerminalCallerLook? = nil
    // It lives as long as the kernel, so nothing has to end.
    deinit {}
}

private let terminals = Late<SpinLock<Terminals>>()
private let numbers = Atomic<UInt64>(0)

/// Before the first terminal, at boot.
public func startTerminals() throws(Errno) {
    var all = try Table<Ref<Tty>?>(capacity: mostTerminals)
    for _ in 0..<mostTerminals { try all.append(nil) }
    try terminals.start(SpinLock(Terminals(all: all), rank: .object))
    try setSessionEnd(terminalSessionEnds)
}

/// The running thread's process, if it runs a program.
public func programCaller(_ context: inout Sleepable) -> TerminalCaller? {
    if !hasProgram() { return nil }
    return programs.value.withCurrent { thread in
        let blocked = thread.locked(&context) { state, name, _ in state.standing(of: name).mask }
        return TerminalCaller(thread.process.share(), blocked: blocked)
    }
}

/// For a test, whose threads of the kernel's stand for processes: another way to find the
/// running thread than `programCaller`, or nil for that.
public func setTerminalCaller(_ look: TerminalCallerLook?, _ context: inout Sleepable) {
    terminals.value.withLock(&context) { all, _ in all.caller = look }
}

/// The running thread's process, if it has one.
func callingProcess(_ context: inout Sleepable) -> Ref<Process>? {
    guard let caller = currentCaller(&context) else { return nil }
    return caller.process.share()
}

private func currentCaller(_ context: inout Sleepable) -> TerminalCaller? {
    let look = terminals.value.withLock(&context) { all, _ in all.caller }
    guard let look else { return programCaller(&context) }
    return look(&context)
}

/// The terminal with this number, if it is still there.
public func terminal(numbered number: UInt64, _ context: inout Sleepable) -> Ref<Tty>? {
    var found: Ref<Tty>? = nil
    terminals.value.withLock(&context) { all, _ in
        for index in 0..<mostTerminals where all.all[index]?.object.number == number && number != 0 {
            found = all.all[index]?.share()
        }
    }
    return found
}

public struct Tty: Counted, ~Copyable {
    public let references = RefCount()
    public let number: UInt64
    let state: SpinLock<TtyState<KernelWorld>>
    /// The session that it controls.
    let session = SpinLock<Ref<Session>?>(nil, rank: .object)
    /// What the first open sets it to.
    private let initial: Termios
    private let kickCode: TerminalKick

    private init(_ initial: Termios, _ discipline: consuming Discipline, _ kick: TerminalKick) {
        number = numbers.wrappingAdd(1, ordering: .relaxed).newValue
        state = SpinLock(TtyState(KernelWorld(), discipline), rank: .object)
        self.initial = initial
        kickCode = kick
    }

    /// A new terminal, which `remove` takes away. `kick` is told when there is output.
    /// `ENOMEM`, `ENOSPC` when there are too many.
    public static func make(
        _ initial: Termios, kick: TerminalKick, _ context: inout Sleepable
    ) throws(Errno) -> Ref<Tty> {
        let discipline = try Discipline(initial)
        guard let tty = Ref(Tty(initial, discipline, kick)) else { throw .ENOMEM }
        var spare: Ref<Tty>? = tty.share()
        terminals.value.withLock(&context) { all, _ in
            for index in 0..<mostTerminals where all.all[index] == nil {
                all.all[index] = spare.take()
                break
            }
        }
        if spare != nil { throw .ENOSPC }
        return tty
    }

    /// Takes it out of the list of terminals, for one that nothing has open.
    public static func remove(_ tty: borrowing Ref<Tty>, _ context: inout Sleepable) {
        var removed: Ref<Tty>? = nil
        terminals.value.withLock(&context) { all, _ in
            for index in 0..<mostTerminals where all.all[index]?.object.number == tty.object.number {
                removed = all.all[index].take()
            }
        }
        var session: Ref<Session>? = nil
        tty.object.session.withLock(&context) { held, _ in session = held.take() }
        // Both are let go with no lock held.
        _ = consume removed
        _ = consume session
    }

    public borrowing func kick(_ context: inout Sleepable) { kickCode(&context) }

    @discardableResult
    borrowing func read<R>(_ context: inout Sleepable, _ body: (inout TtyState<KernelWorld>) -> R) -> R {
        state.withLock(&context) { state, _ in body(&state) }
    }

    var generation: UInt64 { withInterruptsMasked { masked in state.withLock(&masked) { state, _ in state.generation } } }
    /// Grows with each hang-up: a file opened before is dead.
    var revocations: UInt64 { withInterruptsMasked { masked in state.withLock(&masked) { state, _ in state.revocations } } }

    // MARK: Job control

    /// Stock's `tty_wait_background`: returns when the caller may go on, with the generation
    /// for which that holds. A process of the background that may be stopped is sent
    /// `signal`, and waits, until the signal ends the wait or it is in the foreground. `EIO`.
    borrowing func awaitForeground(_ signal: Signal, _ context: inout Sleepable) throws(Failure) -> UInt64 {
        while true {
            let generation = generation
            guard let caller = currentCaller(&context) else { return generation }
            switch checkForeground(number, of: caller.process, signal: signal,
                                   isBlocked: caller.blocked.contains(signal), &context) {
            case .proceed: return generation
            case .refused: throw .errno(.EIO)
            case .signalled: try ttyWaitForeground(state, KernelWorld(), generation: generation, &context)
            }
        }
    }

    /// The caller's process, for the calls that need one. `ENOTTY` for a kernel's thread.
    private func process(_ context: inout Sleepable) throws(Errno) -> Ref<Process> {
        guard let caller = currentCaller(&context) else { throw .ENOTTY }
        return caller.process.share()
    }

    /// Whether this is the controlling terminal of the caller.
    public borrowing func isControlling(_ context: inout Sleepable) -> Bool {
        guard let caller = currentCaller(&context) else { return false }
        return controllingTerminal(of: caller.process, &context) == number
    }

    /// `TIOCSCTTY`. `EPERM`.
    public borrowing func setControlling(_ context: inout Sleepable) throws(Errno) {
        let process = try process(&context)
        let number = number
        try takeControllingTerminal(number, by: process, &context) { session, spinning in
            var spare: Ref<Session>? = session.share()
            self.session.withLock(&spinning) { held, _ in
                if held == nil { held = spare.take() }
            }
            if spare != nil { return false }
            state.withLock(&spinning) { state, inner in state.foregroundChanged(KernelWorld(), &inner) }
            return true
        }
    }

    /// `TIOCNOTTY`. `ENOTTY`, `EPERM`.
    public borrowing func dropControlling(_ context: inout Sleepable) throws(Errno) {
        let process = try process(&context)
        var session: Ref<Session>? = nil
        try giveUpControllingTerminal(number, by: process, &context) { spinning in
            self.session.withLock(&spinning) { held, _ in session = held.take() }
            state.withLock(&spinning) { state, inner in state.foregroundChanged(KernelWorld(), &inner) }
        }
        // Let go with no lock held.
        _ = consume session
    }

    /// `TIOCGPGRP`. `ENOTTY`.
    public borrowing func foregroundGroup(_ context: inout Sleepable) throws(Errno) -> Int32 {
        let process = try process(&context)
        return try foregroundGroupNumber(number, by: process, &context)
    }

    /// `TIOCSPGRP`. `EPERM`, `ENOTTY`, and as `awaitForeground`.
    public borrowing func setForegroundGroup(_ group: Int32, _ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        do throws(Errno) {
            let process = try process(&context)
            try Processes.setForegroundGroup(number, to: group, by: process, &context) { spinning in
                state.withLock(&spinning) { state, inner in state.foregroundChanged(KernelWorld(), &inner) }
            }
        } catch {
            throw .errno(error)
        }
    }

    /// `TIOCGSID`. `ENOTTY`.
    public borrowing func sessionNumber(_ context: inout Sleepable) throws(Errno) -> Int32 {
        let process = try process(&context)
        return try controllingSessionNumber(number, by: process, &context)
    }

    /// A signal to the foreground group, if there is a session. No lock is held.
    borrowing func signalForegroundGroup(_ signal: Signal, _ context: inout Sleepable) {
        var session: Ref<Session>? = nil
        self.session.withLock(&context) { held, _ in session = held?.share() }
        guard let session else { return }
        signalForeground(of: session, terminal: number, SignalInfo(signal, .kernel), &context)
    }

    // MARK: Settings

    /// `TIOCGETA`.
    public borrowing func attributes(_ context: inout Sleepable) -> Termios {
        read(&context) { $0.discipline.termios }
    }

    /// `TIOCSETA`, `TIOCSETAW`, `TIOCSETAF`.
    public borrowing func setAttributes(
        _ new: Termios, _ when: SetWhen, _ context: inout Sleepable
    ) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        if when != .now { try drainOutput(&context) }
        state.withLock(&context) { state, spinning in
            if when == .drainedAndFlushed {
                state.discipline.flush(input: true, output: false)
                state.wakeReaders(KernelWorld(), &spinning)
            }
            if state.discipline.set(new) { state.wakeReaders(KernelWorld(), &spinning) }
        }
        kick(&context)
    }

    /// `TIOCGWINSZ`.
    public borrowing func windowSize(_ context: inout Sleepable) -> WindowSize {
        read(&context) { $0.discipline.windowSize }
    }

    /// `TIOCSWINSZ`, with `SIGWINCH` to the foreground group when it changes.
    public borrowing func setWindowSize(_ size: WindowSize, _ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        let isNew = read(&context) { state -> Bool in
            if state.discipline.windowSize == size { return false }
            state.discipline.windowSize = size
            state.discipline.setStopped(false)
            return true
        }
        if isNew {
            signalForegroundGroup(.windowSize, &context)
            kick(&context)
        }
    }

    // MARK: The queues

    /// `TIOCOUTQ`.
    public borrowing func outputQueued(_ context: inout Sleepable) -> Int {
        read(&context) { $0.discipline.outputCount }
    }

    /// `FIONREAD`.
    public borrowing func inputAvailable(_ context: inout Sleepable) -> Int {
        read(&context) { $0.discipline.available }
    }

    /// `TIOCFLUSH`.
    public borrowing func flush(input: Bool, output: Bool, _ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        state.withLock(&context) { state, spinning in
            state.discipline.flush(input: input, output: output)
            if output { state.outputFlushed(KernelWorld(), &spinning) }
            if input { state.wakeReaders(KernelWorld(), &spinning) }
        }
        kick(&context)
    }

    private borrowing func drainOutput(_ context: inout Sleepable) throws(Failure) {
        kick(&context)
        // Stock's `kern.tty_drainwait`.
        let deadline = platform.value.now() &+ platform.value.frequency &* 300
        try ttyDrain(state, KernelWorld(), deadline: deadline, revocations: revocations, endsFor: .signals, &context)
    }

    /// `TIOCDRAIN`.
    public borrowing func drain(_ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        try drainOutput(&context)
    }

    /// `TIOCSTOP` and `TIOCSTART`.
    public borrowing func setStopped(_ stopped: Bool, _ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        read(&context) { $0.discipline.setStopped(stopped) }
        kick(&context)
    }

    /// `TIOCSTI`: as if `byte` had arrived. Root may; others only on their controlling
    /// terminal (`EACCES`) with a file that was opened to read (`EPERM`).
    public borrowing func inject(_ byte: UInt8, isRead: Bool, _ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        if let caller = currentCaller(&context) {
            var credential: Ref<Credential>? = nil
            caller.process.object.state.withLock(&context) { state, _ in credential = state.credential.share() }
            guard let credential else { throw .errno(.EPERM) }
            do throws(Errno) {
                _ = try authorize(UsePrivilege(.PRIV_TTY_STI), credential.object, on: TheSystem())
            } catch {
                if !isRead { throw .errno(.EPERM) }
                if controllingTerminal(of: caller.process, &context) != number { throw .errno(.EACCES) }
            }
        }
        _ = receive(byte, &context)
        kick(&context)
    }

    /// One character from the line. False: there is no room, and it is to come again after a
    /// kick.
    public borrowing func receive(_ byte: UInt8, _ context: inout Sleepable) -> Bool {
        let result = ttyReceive(state, KernelWorld(), byte, &context)
        if let signal = result.signal { signalForegroundGroup(signal, &context) }
        return result.received == .taken
    }

    /// Whether anything has it open: what arrives at a closed terminal is dropped.
    public borrowing func isOpen(_ context: inout Sleepable) -> Bool { read(&context) { $0.opens > 0 } }

    // MARK: The transmitter

    public borrowing func takeOutput(_ into: inout InlineArray<32, UInt8>, _ context: inout Sleepable) -> Int {
        ttyTakeOutput(state, KernelWorld(), into: &into, &context)
    }

    public borrowing func outputSent(_ context: inout Sleepable) { ttySent(state, KernelWorld(), &context) }

    /// `revoke` of its node: every file that is open on it is dead from now on.
    public borrowing func revoke(_ context: inout Sleepable) {
        state.withLock(&context) { state, spinning in state.hangUp(KernelWorld(), &spinning) }
        kick(&context)
    }

    // MARK: Open and close

    /// Counts an open, and resets the settings at the first. `EBUSY` while it is open for
    /// one only (`TIOCEXCL`), for who is not root.
    borrowing func addOpen(isPrivileged: Bool, _ context: inout Sleepable) throws(Errno) -> UInt64 {
        var result: UInt64? = nil
        let initial = initial
        state.withLock(&context) { state, _ in
            if state.isExclusive && !isPrivileged { return }
            if state.opens == 0 { state.discipline.reset(initial) }
            state.opens += 1
            result = state.revocations
        }
        guard let result else { throw .EBUSY }
        return result
    }

    /// The last close waits for the output to go, a second for each that makes progress, and
    /// then drops what is left.
    borrowing func removeOpen(_ context: inout Sleepable) {
        let isLast = read(&context) { state -> Bool in
            state.opens -= 1
            return state.opens == 0
        }
        if !isLast { return }
        var left = Int.max
        while true {
            let queued = outputQueued(&context)
            if queued >= left { break }
            left = queued
            kick(&context)
            let deadline = platform.value.now() &+ platform.value.frequency
            do throws(Failure) {
                try ttyDrain(state, KernelWorld(), deadline: deadline, revocations: revocations, endsFor: .never,
                             &context)
                break
            } catch {}
        }
        state.withLock(&context) { state, spinning in
            if state.opens != 0 { return }
            state.discipline.closed()
            state.isExclusive = false
            state.outputFlushed(KernelWorld(), &spinning)
        }
    }

    /// `TIOCEXCL` and `TIOCNXCL`.
    public borrowing func setExclusive(_ exclusive: Bool, _ context: inout Sleepable) throws(Failure) {
        _ = try awaitForeground(.terminalOutput, &context)
        read(&context) { $0.isExclusive = exclusive }
    }
}

/// Exit's step 8, for the terminal (stock's `killjobc`): when `process` leads a session with
/// a controlling terminal, the foreground group gets `SIGHUP`, the session lets the terminal
/// go, and the files that are open on it die.
public func terminalSessionEnds(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    var session: Ref<Session>? = nil
    var held: Ref<Tty>? = nil
    let number = controllingTerminal(of: process, &context)
    if number == 0 { return }
    held = terminal(numbered: number, &context)
    sessionLeaderExits(process, &context) { found, spinning in
        guard let tty = held?.share(), tty.object.number == found else { return }
        tty.object.session.withLock(&spinning) { kept, _ in session = kept.take() }
        tty.object.state.withLock(&spinning) { state, inner in state.hangUp(KernelWorld(), &inner) }
    }
    if let held { held.object.kick(&context) }
    // The session's share is let go with no lock held.
    _ = consume session
}
