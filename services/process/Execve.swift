// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Security
import Signals
import Synchronization
import Vfs

// `execve` (docs/lld/process-lifecycle.md, Execve): the others are gathered, what the caller
// gave is copied, the file is looked at, the new program is made beside the old one, and then
// takes its place. Steps 3 to 5 are in ExecveLoad.swift, and the order of the commit in
// ExecveSteps.swift.

/// What the kernel takes of a program's arguments: `ARG_MAX` and `PATH_MAX`, which the layer
/// above has from FreeBSD's headers.
public struct ExecveBounds: BitwiseCopyable, Sendable {
    public let arguments: Int
    public let path: Int
    /// `MAXTSIZ`, `MAXDSIZ` and `MAXSSIZ` of the ISA, the most of each limit.
    public let text, data, stack: UInt64
    public init(arguments: Int, path: Int, text: UInt64, data: UInt64, stack: UInt64) {
        self.arguments = arguments
        self.path = path
        self.text = text
        self.data = data
        self.stack = stack
    }
}

/// Stock's `ps_arg_cache_limit` less the header of its `struct pargs`: the most of the
/// arguments that a process keeps to be shown.
private var mostShownArguments: Int { 256 - 12 }

/// The new program, made and not yet in place, and what it takes of the old one's place.
public struct NewImage: ~Copyable {
    /// Taken at the swap.
    var space: Use<AddressSpace>?
    var text: RunningFile?
    var interpreter: RunningFile?
    var credential: Ref<Credential>?
    var takesIdentity: Bool
    var limits: Ref<Limits>?
    var name: InlineArray<20, UInt8>
    var shownArguments: Table<UInt8>?
    var signalCode: UInt64
    var registers: TrapFrame
    // Filled at the commit.
    var oldSpace: Use<AddressSpace>? = nil
    var oldText: RunningFile? = nil
    var oldInterpreter: RunningFile? = nil

    /// Ends all that it holds.
    consuming func end(_ context: inout Sleepable) {
        space.take()?.end(&context)
        oldSpace.take()?.end(&context)
        text.take()?.end(&context)
        interpreter.take()?.end(&context)
        oldText.take()?.end(&context)
        oldInterpreter.take()?.end(&context)
    }
}

/// The path, the arguments and the environment of the running program.
@inline(never) private func copyArguments(
    _ path: UserInput?, _ arguments: UserInput, _ environment: UserInput, _ bounds: ExecveBounds,
    of space: borrowing Use<AddressSpace>, into copied: inout ProgramArguments?, _ context: inout Sleepable
) throws(Errno) -> Table<UInt8> {
    var name = try zeroBytes(0)
    if let path {
        var buffer = try zeroBytes(bounds.path)
        var into = buffer.mutableContiguousBytes
        let length: Int
        do throws(Errno) {
            length = try space.object.copyInString(path, into: &into, &context)
        } catch {
            throw error == .ENAMETOOLONG ? .E2BIG : error
        }
        name = try Table(capacity: length)
        for index in 0..<length { try name.append(buffer[index]) }
    }
    var new = try ProgramArguments(limit: bounds.arguments)
    try new.copyIn(arguments, environment, of: space, &context)
    if new.argumentCount == 0 { throw .EINVAL }
    copied = consume new
    return name
}

/// The kernel's state of a new program, taken from the arguments before they go.
private func shown(_ arguments: borrowing ProgramArguments) throws(Errno) -> Table<UInt8>? {
    let count = arguments.argumentBytes
    if count > mostShownArguments { return nil }
    var bytes = try Table<UInt8>(capacity: count)
    for index in 0..<count { try bytes.append(arguments.byte(at: index)) }
    return bytes
}

/// Steps 5 and 6, past which nothing of them is the caller's to be told: what fails here
/// kills the process, as stock's has no program to go back to.
@inline(never) private func makeImage(
    _ given: consuming PreparedProgram, _ bounds: ExecveBounds, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> NewImage {
    var prepared = given
    var loaded: LoadedProgram
    do throws(Failure) {
        loaded = try prepared.load(bounds, caller, &context)
    } catch {
        prepared.end(&context)
        throw error
    }
    var registers = withUserFrame { frame -> TrapFrame in
        var copy = frame.copy()
        copy.start(at: 0, stack: 0)
        return copy.all
    }
    var signalCode: UInt64 = 0
    var credential: Ref<Credential>? = nil
    var limits: Ref<Limits>? = nil
    var shownArguments: Table<UInt8>? = nil
    let takesIdentity = caller.credential.object.takesIdentity(running: prepared.attributes, isHonoured: true)
    do throws(Errno) {
        signalCode = try format(of: .freebsd).start(
            &loaded.start, &prepared.arguments, prepared.path, loaded.space, &registers, &context)
        if let new = try caller.credential.object.running(prepared.attributes, isHonoured: true) {
            guard let made = Ref(new) else { throw .ENOMEM }
            credential = consume made
        }
        if let asked = loaded.stackLimit { limits = try raised(caller.limits, stackTo: asked) }
        shownArguments = try shown(prepared.arguments)
    } catch {
        loaded.interpreter.take()?.end(&context)
        loaded.space.end(&context)
        prepared.end(&context)
        throw .errno(error)
    }
    let name = prepared.name
    return NewImage(
        space: loaded.space, text: prepared.takeFile(), interpreter: loaded.interpreter,
        credential: credential, takesIdentity: takesIdentity, limits: limits, name: name,
        shownArguments: shownArguments, signalCode: signalCode, registers: registers)
}

private func raised(_ old: borrowing Ref<Limits>, stackTo value: UInt64) throws(Errno) -> Ref<Limits> {
    let limits = Limits { kind in
        var limit = old.object[kind]
        if kind == .stack { limit.current = value }
        return limit
    }
    guard let new = Ref(limits) else { throw .ENOMEM }
    return new
}

// MARK: The commit

extension ProgramThread: ExecveHost {
    public borrowing func takeNewMemory(_ new: inout NewImage, _ context: inout Sleepable) {
        guard let space = new.space.take() else { panic("a new program without memory") }
        var given: Use<AddressSpace>? = space.share()
        process.object.state.withLock(&context) { state, _ in
            new.oldSpace = state.space.take()
            state.space = given.take()
        }
        AddressSpace.enter(space)
        // The process has it.
        space.end(&context)
    }

    public borrowing func takeNewState(_ new: inout NewImage, _ context: inout Sleepable) -> Bool {
        let isWhole = takeOwnTables(&context)
        takeImage(&new, &context)
        return isWhole
    }

    /// A descriptor table and directories that no other process has, and no descriptor that
    /// is closed on `execve`. The others of this one are gone, and what the running thread
    /// had lent is given back, so any use beside the process's own is another process's.
    @inline(never) private borrowing func takeOwnTables(_ context: inout Sleepable) -> Bool {
        if !takeOwnDescriptors(&context) || !takeOwnDirectories(&context) { return false }
        var table: Use<DescriptorTable>? = nil
        process.object.state.withLock(&context) { state, _ in table = state.files?.share() }
        table?.object.execute(&context)
        table.take()?.end(&context)
        return true
    }

    @inline(never) private borrowing func takeOwnDescriptors(_ context: inout Sleepable) -> Bool {
        var shared: Use<DescriptorTable>? = nil
        process.object.state.withLock(&context) { state, _ in
            if state.files?.object.uses.value ?? 0 > 1 { shared = state.files?.share() }
        }
        guard let old = shared.take() else { return true }
        var own: Use<DescriptorTable>? = nil
        do throws(Errno) {
            own = try old.object.fork(&context)
        } catch {
            old.end(&context)
            return false
        }
        old.end(&context)
        process.object.state.withLock(&context) { state, _ in swap(&state.files, &own) }
        own.take()?.end(&context)
        return true
    }

    /// As above, for a parent or child that shares the current directory and the mask.
    @inline(never) private borrowing func takeOwnDirectories(_ context: inout Sleepable) -> Bool {
        var shared: Use<Directories>? = nil
        process.object.state.withLock(&context) { state, _ in
            if state.directories?.object.uses.value ?? 0 > 1 { shared = state.directories?.share() }
        }
        guard let old = shared.take() else { return true }
        var own: Use<Directories>? = nil
        do throws(Errno) {
            own = try old.object.copy(keepsMask: true, &context)
        } catch {
            old.end(&context)
            return false
        }
        old.end(&context)
        process.object.state.withLock(&context) { state, _ in swap(&state.directories, &own) }
        own.take()?.end(&context)
        return true
    }

    /// The actions, the thread's own stack, the credential, the name and the rest.
    @inline(never) private borrowing func takeImage(_ new: inout NewImage, _ context: inout Sleepable) {
        var oldLimits: Ref<Limits>? = nil
        var oldCredential: Ref<Credential>? = nil
        var oldArguments: Table<UInt8>? = nil
        process.object.state.withLock(&context) { state, _ in
            let thrown = state.signals.actions.resetForExecution()
            state.throwAwayEverywhere(thrown)
            share.withValue(&state) {
                $0.signals.resetForExecution()
                $0.signals.maskBefore = nil
                $0.signals.callEndsByHandler = false
            }
            state.contract = .freebsd
            if let credential = new.credential.take() {
                var given = credential
                swap(&state.credential, &given)
                oldCredential = consume given
            }
            if let limits = new.limits.take() { oldLimits = exchange(&state.limits, with: limits) }
            state.hasExecuted = true
            if new.takesIdentity {
                state.hasChangedIdentity = true
            } else {
                if state.credential.object.user == state.credential.object.realUser
                    && state.credential.object.group == state.credential.object.realGroup {
                    state.hasChangedIdentity = false
                }
            }
            state.image.name = new.name
            oldArguments = exchange(&state.image.arguments, with: new.shownArguments.take())
            new.oldText = state.image.text.take()
            new.oldInterpreter = state.image.interpreter.take()
            state.image.text = new.text.take()
            state.image.interpreter = new.interpreter.take()
            state.image.signalCode = new.signalCode
            process.object.lentHasChanged(&state)
        }
        _ = consume oldLimits
        _ = consume oldCredential
        _ = consume oldArguments
    }

    public borrowing func giveMemoryBack(_ context: inout Sleepable) {
        process.object.state.withLock(&context) { state, spinning in
            if !state.isBorrowing { return }
            state.isBorrowing = false
            process.object.released.wakeAll(&state, &spinning)
        }
    }

    public borrowing func endOldProgram(_ new: inout NewImage, _ context: inout Sleepable) {
        new.oldSpace.take()?.end(&context)
        new.oldText.take()?.end(&context)
        new.oldInterpreter.take()?.end(&context)
    }
}

/// Stock's `fdcheckstd`: a program that takes another identity has its first three
/// descriptors, so that what it opens is not taken for one of them.
@inline(never) private func openStandardDescriptors(
    _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) {
    for number in 0..<3 {
        do throws(Errno) {
            let file = try caller.files.object.file(Descriptor(Int32(number)), .none, &context)
            file.end(&context)
            continue
        } catch {
            if error != .EBADF { throw .errno(error) }
        }
        let file = try openFile(
            from: nil, ("/dev/null" as StaticString).bytes, .read | .write, .none, creationMode: 0, caller,
            &context)
        do throws(Errno) {
            _ = try caller.files.object.enter(file, .none, limit: caller.mostDescriptors, minimum: number, &context)
        } catch {
            throw .errno(error)
        }
    }
}

// MARK: The call

/// How `execve` ended for the thread that called.
public enum Executed: Equatable, Sendable {
    /// The new program is in place, and its registers are in the frame.
    case started
    /// The process has no program to go on with, and ends.
    case killed
}

/// Steps 3 to 6 in a frame of their own: the path is walked deep, with nothing of the commit
/// on the stack. False when the process has no program to go back to.
@inline(never) private func makeProgram(
    _ source: consuming ProgramSource, _ arguments: consuming ProgramArguments, _ bounds: ExecveBounds,
    _ caller: borrowing FileCaller, into made: inout NewImage?, _ context: inout Sleepable
) throws(Failure) -> Bool {
    let prepared = try prepareProgram(source, arguments, caller, &context)
    do throws(Failure) {
        made = try makeImage(prepared, bounds, caller, &context)
        return true
    } catch {
        return false
    }
}

extension ProgramThread {
    /// Steps 3 to 7, for a thread that has gathered the others at the boundary and has lent
    /// nothing but `caller`. An error leaves the old program as it was, and the gathering
    /// stands. Otherwise the gathering is over.
    @inline(never) public borrowing func replaceImage(
        _ source: consuming ProgramSource, _ arguments: consuming ProgramArguments, _ bounds: ExecveBounds,
        _ caller: inout Caller,
        _ context: inout Sleepable
    ) throws(Failure) -> Executed {
        var made: NewImage? = nil
        if !(try makeProgram(source, arguments, bounds, caller.file, into: &made, &context)) { return kill(&context) }
        return startNew(&made, &caller, &context)
    }

    /// Step 7 and what comes after it.
    @inline(never) private borrowing func startNew(
        _ made: inout NewImage?, _ caller: inout Caller, _ context: inout Sleepable
    ) -> Executed {
        guard var new = made.take() else { panic("no new program") }
        // What the thread had of the old one, so that the process's uses are the last.
        caller.empty(&context)
        let registers = new.registers
        let takesIdentity = new.takesIdentity
        let isWhole = commitInOrder(&new, &context)
        new.end(&context)
        // Another thread may have dropped the last use of a file as it ended.
        finishDropped(&context)
        caller.refresh(&context)
        resetOwnUserRegisters()
        withUserFrame { frame in
            // A thread that the kernel started has not been in a program, and its frame has
            // whatever the stack had. `setRegisters` judges the new ones against it.
            frame.start(at: 0, stack: 0)
            do throws(Errno) {
                try frame.setRegisters(registers)
            } catch {
                panic("a new program's registers are not a program's")
            }
        }
        if !isWhole { return killGathered(&context) }
        if takesIdentity {
            do throws(Failure) {
                try openStandardDescriptors(caller.file, &context)
            } catch {
                return killGathered(&context)
            }
        }
        return .started
    }

    /// Ends the gathering, and the process by `SIGABRT`.
    private borrowing func kill(_ context: inout Sleepable) -> Executed {
        endGathering(&context)
        return killGathered(&context)
    }

    private borrowing func killGathered(_ context: inout Sleepable) -> Executed {
        endProcess(.killed(.abort, hasCore: false), &context)
        return .killed
    }

    /// `execve` and `fexecve`, by the running thread, inside its system call. `path` is nil
    /// for `fexecve`. `interrupted` with a restart when another thread gathers.
    public borrowing func execute(
        _ path: UserInput?, or descriptor: Int32, _ argumentVector: UserInput, _ environment: UserInput,
        _ caller: inout Caller, _ context: inout Sleepable
    ) throws(Failure) -> Executed {
        let bounds = execveBounds
        // Step 1.
        if !gatherAtBoundary(&context) { throw .interrupted(restart: true) }
        do throws(Failure) {
            // Step 2.
            var arguments: ProgramArguments? = nil
            let name = try raising { () throws(Errno) in
                try copyArguments(path, argumentVector, environment, bounds, of: caller.space, into: &arguments, &context)
            }
            guard let copied = arguments.take() else { panic("arguments that were not copied") }
            let source: ProgramSource
            if path != nil { source = .path(name) } else { source = .descriptor(descriptor) }
            return try replaceImage(source, copied, bounds, &caller, &context)
        } catch {
            endGathering(&context)
            throw error
        }
    }
}
