// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Security
import Signals
import Synchronization
import Vfs

// `fork`, `vfork` and `rfork` with `RFPROC` (docs/lld/process-lifecycle.md, Fork): a
// transaction, in which all that can fail comes first. The steps that race are in
// ForkSteps.swift.

/// What the child is to have of its parent. Without a descriptor flag it shares the table and
/// the directories.
public struct ForkOptions: BitFlags {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    /// `RFFDG`.
    public static var copyDescriptors: ForkOptions { ForkOptions(rawValue: 1) }
    /// `RFCFDG`: an empty table.
    public static var cleanDescriptors: ForkOptions { ForkOptions(rawValue: 2) }
    /// `RFMEM`.
    public static var shareMemory: ForkOptions { ForkOptions(rawValue: 4) }
    /// `RFPPWAIT`: the parent waits until the child has given the memory back.
    public static var parentWaits: ForkOptions { ForkOptions(rawValue: 8) }
    /// `RFNOWAIT`: the child is its reaper's at once.
    public static var noWait: ForkOptions { ForkOptions(rawValue: 16) }
    /// Signals with handlers have none in the child, as for `RFSPAWN`.
    public static var dropCaught: ForkOptions { ForkOptions(rawValue: 32) }

    /// What `fork`, `vfork` and `rfork(RFSPAWN)` ask for.
    public static var fork: ForkOptions { .copyDescriptors }
    public static var vfork: ForkOptions { .copyDescriptors | .shareMemory | .parentWaits }
    public static var spawn: ForkOptions { .vfork | .dropCaught }
}

/// What a child's one thread does once it has its object, its registers, its frame and its
/// memory. A program's enters it; the tests have threads that stand for programs.
public protocol ForkedThread {
    /// If it returns, the thread has ended all that it had.
    static func run(_ context: inout Sleepable)
}

/// The child goes back to the program, by the way back.
public enum ForkedProgram: ForkedThread {
    public static func run(_ context: inout Sleepable) { enterProgram(consume context) }
}

/// What the child's thread takes with it.
struct ForkStart: Counted, ~Copyable {
    let references = RefCount()
    let thread: Ref<ProgramThread>
    /// The parent's, with the result of a child.
    let frame: UserFrame
    let registers: ThreadOwned<UserRegisters>
    /// `thr_new`'s base of the thread's own data, on the ISAs that keep it outside the frame.
    var threadPointer: UInt64? = nil
}

enum ForkedBody<Child: ForkedThread>: ThreadBody {
    static func run(_ object: consuming Ref<ForkStart>, _ context: inout Sleepable) {
        programs.value.give(object.object.thread.share())
        _ = programs.value.withCurrent { thread -> Void in
            thread.startRunning(&context)
            object.object.registers.adopt()
            giveUserRegisters(object.object.registers.take())
            withUserFrame { $0.adopt(object.object.frame) }
            if let base = object.object.threadPointer { setThreadBase(base) }
            thread.withCaller(&context) { caller, _ in AddressSpace.enter(caller.space) }
        }
        // Before the program runs: this function may not return.
        _ = consume object
        Child.run(&context)
        endCurrentThread(consume context)
    }
}

/// The base that the running thread's program reaches its own data by. It passed the
/// caller's checks. riscv64 has it in the frame.
private func setThreadBase(_ base: UInt64) {
    #if arch(x86_64)
    do throws(Errno) { try setUserFsBase(base) } catch { panic("a thread's base that was checked is refused") }
    #elseif arch(arm64)
    setUserThreadPointer(base)
    #endif
}

// MARK: The call

/// `fork`, `vfork` and `rfork`, by the running thread, inside its system call. Returns the
/// child's process id; the child's frame has its own result. `EAGAIN`, `ENOMEM`, or
/// `interrupted` with a restart, when the call is to be made again.
public func forkProcess(
    _ thread: borrowing ProgramThread, _ options: ForkOptions, _ context: inout Sleepable
) throws(Failure) -> Int32 {
    try forkProcess(thread, options, running: ForkedProgram.self, &context)
}

/// The same with another way for the child's thread to run.
@inline(never) public func forkProcess<Child: ForkedThread>(
    _ thread: borrowing ProgramThread, _ options: ForkOptions, running _: Child.Type, _ context: inout Sleepable
) throws(Failure) -> Int32 {
    // Step 1: a copy of memory is taken with the other threads out of the way.
    let gathers = !options.contains(.shareMemory) && thread.hasOtherThreads(&context)
    if gathers && !thread.gatherAtBoundary(&context) { throw .interrupted(restart: true) }
    var child: Ref<Process>? = nil
    var number: Int32 = 0
    var failure: Failure? = nil
    do throws(Failure) {
        number = try thread.forkWithPlaces(options, Child.self, &child, &context)
    } catch {
        failure = error
    }
    // Step 6, and where fork gives up.
    if gathers { thread.endGathering(&context) }
    if let failure {
        // Stock's pause, so that a program that tries again and again is slowed down.
        if failure == .errno(.EAGAIN) {
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 2, &context)
        }
        throw failure
    }
    if options.contains(.parentWaits), let child = child.take() { thread.waitForMemoryBack(from: child, &context) }
    return number
}

extension ProgramThread: ForkHost {
    public borrowing func noteSignals(_ context: inout Sleepable) -> UInt64 {
        processTree.value.withLock(&context) { tree, spinning in
            tree.signalsNoted(by: ProcessRef(process, &tree), &spinning)
        }
    }

    public borrowing func hasSignalToActOn(_ context: inout Sleepable) -> Bool {
        lockedWithTree(&context) { outside, target, name, spinning in
            if target.peekSignal(for: name, outside).signal == nil { return false }
            // A wait's look may have cleared the bit.
            target.lookAgain(name, &spinning)
            return true
        }
    }

    borrowing func hasOtherThreads(_ context: inout Sleepable) -> Bool {
        process.object.state.withLock(&context) { state, _ in state.threads.count > 1 }
    }

    /// Step 2's limits, and the places under them are given back if the rest fails.
    @inline(never) fileprivate borrowing func forkWithPlaces<Child: ForkedThread>(
        _ options: ForkOptions, _: Child.Type, _ child: inout Ref<Process>?, _ context: inout Sleepable
    ) throws(Failure) -> Int32 {
        let user = try takePlaces(&context)
        do throws(Failure) {
            guard let noted = noteThenLook(&context) else { throw .interrupted(restart: true) }
            return try makeChild(options, Child.self, noted: noted, user: user, &child, &context)
        } catch {
            processTree.value.withLock(&context) { tree, _ in
                tree.placeSettled()
                tree.giveUserPlaceBack(of: user)
            }
            throw error
        }
    }

    /// A place under `kern.maxproc` and one under the user's `RLIMIT_NPROC`: stock's
    /// `EAGAIN`. Returns the user.
    @inline(never) private borrowing func takePlaces(_ context: inout Sleepable) throws(Failure) -> UInt32 {
        var held: Ref<Credential>? = nil
        var limit: UInt64 = 0
        process.object.state.withLock(&context) { state, _ in
            held = state.credential.share()
            limit = state.limits?.object[.processes].current ?? 0
        }
        guard let credential = held.take() else { panic("a process without a credential") }
        let user = credential.object.realUser
        let isAboveAll = isGranted(.PRIV_MAXPROC, credential.object)
        let isAboveOwn = isGranted(.PRIV_PROC_LIMIT, credential.object)
        var new: Ref<UserPlaces>? = nil
        while true {
            var isFull = false
            var isTaken = false
            var refusal: Errno? = nil
            processTree.value.withLock(&context) { tree, _ in
                do throws(Errno) {
                    try tree.takePlace(isPrivileged: isAboveAll)
                } catch {
                    isFull = true
                    refusal = error
                    return
                }
                do throws(Errno) {
                    isTaken = try tree.takeUserPlace(of: user, limit: limit, isPrivileged: isAboveOwn, new: &new)
                } catch {
                    refusal = error
                }
                if !isTaken { tree.placeSettled() }
            }
            if let refusal {
                if isFull { sayFull(user) }
                throw .errno(refusal)
            }
            if isTaken { return user }
            new = Ref(UserPlaces(user: user))
            if new == nil { throw .errno(.ENOMEM) }
        }
    }

    /// Stock's line, at most once a second.
    @inline(never) private borrowing func sayFull(_ user: UInt32) {
        let now = platform.value.now()
        let last = saidFull.load(ordering: .relaxed)
        if last != 0 && now &- last < platform.value.frequency { return }
        if !saidFull.compareExchange(expected: last, desired: now, ordering: .relaxed).exchanged { return }
        log("maxproc limit exceeded by uid \(user) (pid \(process.object.id)); see tuning(7) and login.conf(5)")
    }

    // MARK: Steps 3 to 6

    /// Step 3: makes everything; 4: an id; 5: the commit; 6: the thread is ready. Undoes all
    /// of it when something fails, or a signal has come.
    @inline(never) private borrowing func makeChild<Child: ForkedThread>(
        _ options: ForkOptions, _: Child.Type, noted: UInt64, user: UInt32, _ made: inout Ref<Process>?,
        _ context: inout Sleepable
    ) throws(Failure) -> Int32 {
        do throws(Errno) {
            let child = try newChild(options, &context)
            let number = child.object.id
            let isMade: Bool
            do throws(Errno) {
                isMade = try start(child, Child.self, options, noted: noted, user: user, &context)
            } catch {
                discard(child, &context)
                throw error
            }
            if isMade {
                made = child.share()
                return number
            }
            discard(child, &context)
        } catch {
            throw .errno(error)
        }
        throw .interrupted(restart: true)
    }

    /// The process, *making*, with its id and no thread. Only the running thread knows it.
    @inline(never) private borrowing func newChild(
        _ options: ForkOptions, _ context: inout Sleepable
    ) throws(Errno) -> Ref<Process> {
        var holdings = Holdings()
        do throws(Errno) {
            try holdings.take(from: process.object, options, &context)
        } catch {
            holdings.end(&context)
            throw error
        }
        let random = UInt32(truncatingIfNeeded: platform.value.now())
        var number: Int32 = 0
        do throws(Errno) {
            try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
                number = try tree.reserveId(random: random)
            }
        } catch {
            holdings.end(&context)
            throw error
        }
        do throws(Errno) {
            return try assemble(number, options, &holdings)
        } catch {
            holdings.end(&context)
            processTree.value.withLock(&context) { tree, _ in tree.releaseId(number) }
            throw error
        }
    }

    @inline(never) private borrowing func assemble(
        _ number: Int32, _ options: ForkOptions, _ holdings: inout Holdings
    ) throws(Errno) -> Ref<Process> {
        guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: process.object.serial)) else {
            throw .ENOMEM
        }
        let links = ProcessLinks(parent: nil, reaper: nil, group: nil)
        let made = try Process(id: number, childSignal: record, links: links) {
            (serial) throws(Errno) in holdings.state(serial, options)
        }
        guard let child = Ref(made) else { throw .ENOMEM }
        return child
    }

    /// Gives back all of a child that nobody has seen. Its thread is not on its list.
    @inline(never) private borrowing func discard(_ child: borrowing Ref<Process>, _ context: inout Sleepable) {
        let number = child.object.id
        child.object.endFiles(&context)
        child.object.endSpace(&context)
        child.object.endRest(&context)
        processTree.value.withLock(&context) { tree, _ in tree.releaseId(number) }
    }

    /// The child's thread, and then step 5. False when a signal came, or the parent must stop
    /// or end.
    @inline(never) private borrowing func start<Child: ForkedThread>(
        _ child: borrowing Ref<Process>, _: Child.Type, _ options: ForkOptions, noted: UInt64, user: UInt32,
        _ context: inout Sleepable
    ) throws(Errno) -> Bool {
        var registers = try UserRegisters()
        copyOwnUserRegisters(into: &registers)
        var frame = withUserFrame { $0.copy() }
        // The child's result: 0, and on amd64 1 where the parent has its second value.
        #if arch(x86_64)
        frame.setResult(0, 1)
        #else
        frame.setResult(0, 0)
        #endif
        let prepared = try prepare(
            ForkedBody<Child>.self, ThreadName("process", Int(child.object.id)), priority: 120, &context)
        var signals = ThreadSignals(mask: .none)
        locked(&context) { state, _, _ in share.withValue(&state) { signals = $0.signals.child() } }
        guard let thread = Ref(ProgramThread(id: prepared.id, of: child.share(), mask: signals.mask)) else {
            prepared.discard(&context)
            throw .ENOMEM
        }
        guard let box = Ref(ForkStart(thread: thread.share(), frame: frame, registers: ThreadOwned(registers))) else {
            prepared.discard(&context)
            throw .ENOMEM
        }
        // Before the child can be seen, so that who sends to it then reaches the thread.
        thread.object.runs(as: prepared.ref)
        child.object.state.withLock(&context) { state, _ in
            state.add(thread)
            thread.object.share.withValue(&state) { swap(&$0.signals, &signals) }
        }
        if !commit(child, options, noted: noted, user: user, &context) {
            child.object.state.withLock(&context) { state, _ in state.takeBack(thread) }
            prepared.discard(&context)
            return false
        }
        prepared.start(box, &context)
        return true
    }

    /// Step 5, under the tree's lock: the child is linked, *alive*, and can be seen.
    @inline(never) private borrowing func commit(
        _ child: borrowing Ref<Process>, _ options: ForkOptions, noted: UInt64, user: UInt32,
        _ context: inout Sleepable
    ) -> Bool {
        processTree.value.withLock(&context) { (tree, spinning) -> Bool in
            let parent = ProcessRef(process, &tree)
            let mayNot = process.object.state.withLock(&spinning) { state, _ in
                // Its end is asked for already. A wait's look may have cleared *stop*.
                if state.isStopped { setOwnAttention(.stop) }
                let isEnding = share.withValue(&state) { $0.isEnding }
                return state.isStopped || isEnding || state.gathering?.kind == .end
            }
            if mayNot { return false }
            if !tree.commitFork(
                child, of: parent, noted: noted, noWait: options.contains(.noWait), &spinning) { return false }
            tree.placeSettled()
            child.object.links.withValue(&tree) { $0.chargedUser = user }
            return true
        }
    }

    /// `vfork`'s wait, for the child to call `execve` or to be a zombie.
    @inline(never) fileprivate borrowing func waitForMemoryBack(
        from child: consuming Ref<Process>, _ context: inout Sleepable
    ) {
        waitAsVforkParent(&context) { context in
            do throws(WaitEnd) {
                let _: Bool = try child.object.state.wait(
                    on: child.object.released, &context, reason: "vfork", deadline: nil, endsFor: .end
                ) { state, _ -> Bool? in state.isBorrowing ? nil : true }
                return true
            } catch {
                return false
            }
        }
    }
}

private let saidFull = Atomic<UInt64>(0)

private func isGranted(_ privilege: Privilege, _ credential: borrowing Credential) -> Bool {
    do throws(Errno) {
        try credential.check(privilege)
        return true
    } catch {
        return false
    }
}

extension ProcessState {
    /// Takes a thread of a child that is given up off its list again.
    mutating func takeBack(_ thread: borrowing Ref<ProgramThread>) {
        unlink(ListedThread(thread, &self))
    }
}

// MARK: What the child gets

/// What the child is made of, until its `Process` has it.
private struct Holdings: ~Copyable {
    var space: Use<AddressSpace>? = nil
    var files: Use<DescriptorTable>? = nil
    var directories: Use<Directories>? = nil
    var limits: Ref<Limits>? = nil
    var credential: Ref<Credential>? = nil
    var actions: SignalActions? = nil
    var image = Image()
    var contract = Contract.freebsd
    var hasChangedIdentity = false
    var nice: Int8 = 0

    /// All that can fail, one after the other. What is here after a failure, `end` gives
    /// back. `ENOMEM`.
    mutating func take(
        from parent: borrowing Process, _ options: ForkOptions, _ context: inout Sleepable
    ) throws(Errno) {
        // Made before the lock: the copy under it allocates nothing.
        var copied = try SignalActions()
        parent.state.withLock(&context) { state, _ in
            copied.copy(from: state.signals.actions)
            contract = state.contract
            hasChangedIdentity = state.hasChangedIdentity
            nice = state.nice
            limits = state.limits?.share()
            credential = state.credential.share()
        }
        // The child has nothing pending that they would be thrown away from.
        if options.contains(.dropCaught) { _ = copied.dropCaught() }
        actions = consume copied
        try takeImage(from: parent, &context)
        try takeSpace(from: parent, options, &context)
        try takeFiles(from: parent, options, &context)
        try takeDirectories(from: parent, options, &context)
    }

    /// Its name, arguments and text vnode.
    @inline(never) private mutating func takeImage(
        from parent: borrowing Process, _ context: inout Sleepable
    ) throws(Errno) {
        while true {
            var count = -1
            parent.state.withLock(&context) { state, _ in
                count = state.image.arguments?.count ?? -1
            }
            var copy: Table<UInt8>? = nil
            if count >= 0 {
                var new = try Table<UInt8>(capacity: count)
                for _ in 0..<count { try new.append(0) }
                copy = consume new
            }
            var text: Use<Vnode>? = nil
            var interpreter: Use<Vnode>? = nil
            // Another thread may have made another image meanwhile, with `execve`.
            let isSame = parent.state.withLock(&context) { state, _ in
                if (state.image.arguments?.count ?? -1) != count { return false }
                for index in 0..<max(count, 0) { copy![index] = state.image.arguments?[index] ?? 0 }
                image.name = state.image.name
                // The child's memory is the parent's, so it returns from a handler the same way.
                image.signalCode = state.image.signalCode
                text = state.image.text?.shareVnode()
                interpreter = state.image.interpreter?.shareVnode()
                return true
            }
            if !isSame { continue }
            image.arguments = copy.take()
            // The parent runs them, so the child may: `start` cannot fail.
            do throws(Errno) {
                if let use = text.take() { image.text = try RunningFile.start(use, &context) }
                if let use = interpreter.take() { image.interpreter = try RunningFile.start(use, &context) }
            } catch {
                panic("a file that is run is open for writing")
            }
            return
        }
    }

    @inline(never) private mutating func takeSpace(
        from parent: borrowing Process, _ options: ForkOptions, _ context: inout Sleepable
    ) throws(Errno) {
        let theirs = parent.state.withLock(&context) { state, _ in state.space?.share() }
        guard let theirs else { panic("a process without memory forks") }
        if options.contains(.shareMemory) {
            space = consume theirs
            return
        }
        do throws(Errno) {
            space = try theirs.object.fork(&context)
        } catch {
            theirs.end(&context)
            throw error
        }
        theirs.end(&context)
    }

    @inline(never) private mutating func takeFiles(
        from parent: borrowing Process, _ options: ForkOptions, _ context: inout Sleepable
    ) throws(Errno) {
        if options.contains(.cleanDescriptors) {
            guard let table = Ref(try DescriptorTable()) else { throw .ENOMEM }
            files = Use(new: table)
            return
        }
        let theirs = parent.state.withLock(&context) { state, _ in state.files?.share() }
        guard let theirs else { panic("a process without descriptors forks") }
        if !options.contains(.copyDescriptors) {
            files = consume theirs
            return
        }
        do throws(Errno) {
            files = try theirs.object.fork(&context)
        } catch {
            theirs.end(&context)
            throw error
        }
        theirs.end(&context)
    }

    @inline(never) private mutating func takeDirectories(
        from parent: borrowing Process, _ options: ForkOptions, _ context: inout Sleepable
    ) throws(Errno) {
        let theirs = parent.state.withLock(&context) { state, _ in state.directories?.share() }
        guard let theirs else { panic("a process without directories forks") }
        let isCopied = options.contains(.copyDescriptors) || options.contains(.cleanDescriptors)
        if !isCopied {
            directories = consume theirs
            return
        }
        do throws(Errno) {
            directories = try theirs.object.copy(keepsMask: options.contains(.copyDescriptors), &context)
        } catch {
            theirs.end(&context)
            throw error
        }
        theirs.end(&context)
    }

    /// The child's state, which takes what is needed to make one.
    mutating func state(_ serial: UInt64, _ options: ForkOptions) -> ProcessState {
        var state = ProcessState(
            serial: serial, space: space.take(), files: files.take()!, directories: directories.take()!,
            limits: limits.take()!, credential: credential.take()!, signals: SignalState(actions.take()!),
            contract: contract)
        swap(&state.image, &image)
        state.hasChangedIdentity = hasChangedIdentity
        state.nice = nice
        state.isBorrowing = options.contains(.parentWaits)
        return state
    }

    mutating func end(_ context: inout Sleepable) {
        files.take()?.end(&context)
        directories.take()?.end(&context)
        space.take()?.end(&context)
        image.text.take()?.end(&context)
        image.interpreter.take()?.end(&context)
    }
}
