// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Signals
import Synchronization

/// What a thread leaves for its way back, where all endings happen.
public enum EndingNote: Equatable, BitwiseCopyable, Sendable {
    /// `thr_exit`.
    case thread
    /// `_exit`, or a signal that kills.
    case process(ExitStatus)
}

/// The side of a thread that its process's lock guards.
public struct ThreadShare: ~Copyable {
    /// The list's own reference to the next one.
    public var next: Ref<ProgramThread>? = nil
    /// Its own name, from when it is put on the list.
    var myself: ListedThread? = nil
    /// It waits at the boundary or in `vfork`, and touches nothing of the process until it has
    /// looked again under this lock. It counts as stopped.
    public var isParked = false
    /// It stopped inside a wait.
    public var isStopped = false
    /// It is on its way out: `thr_exit` marks itself, a gathering the others.
    public var isEnding = false
    /// `thr_wake` has come, for the next `thr_suspend`.
    public var isWoken = false
    public var note: EndingNote? = nil
    public var signals: ThreadSignals
    init(signals: consuming ThreadSignals) { self.signals = signals }
}

/// The program's side of a thread. `Programs` keeps it for the running thread.
public struct ProgramThread: Numbered, ~Copyable {
    public let references = RefCount()
    /// `td_tid`.
    public let id: Int32
    public let serial: UInt64
    public let process: Ref<Process>
    /// Where its `Thread` is, for whoever holds the process's lock while it is on the list.
    /// 0 until it is made.
    let thread = Atomic<UInt64>(0)
    public let share: GuardedCell<ThreadShare, ProcessState>
    /// Filled by the thread itself, as it starts.
    private let caller: ThreadOwned<Caller>

    private static let lastSerial = Atomic<UInt64>(0)

    /// Before the thread is on the list, or by `startRunning`, so that whoever posts a signal
    /// reaches it.
    public borrowing func runs(as thread: ThreadRef) {
        // Releasing: pairs with the load of whoever asks it to look.
        self.thread.store(thread.rawValue, ordering: .releasing)
    }

    public init(id: Int32, of process: consuming Ref<Process>, mask: SignalSet) {
        self.id = id
        // Relaxed: only that no two are the same matters.
        serial = Self.lastSerial.wrappingAdd(1, ordering: .relaxed).newValue
        share = GuardedCell(ThreadShare(signals: ThreadSignals(mask: mask)), key: process.object.serial)
        caller = ThreadOwned(Caller(thread: id, process: process.share()))
        self.process = process
    }

    /// The first thing that the new thread does, after `Programs.give`. Whoever made it has
    /// put it on the list, with `ProcessState.add`.
    public borrowing func startRunning(_ context: inout Sleepable) {
        runs(as: KernelWorld().currentThread())
        caller.adopt()
        // Before it looks for an end that is under way: whoever gathers for one waits until
        // this thread has left the list, so the process still has all of it.
        caller.withValue { $0.refresh(&context) }
        begin(&context)
    }

    /// Lends what the thread has of its process, up to date, for one call or one step of the
    /// way back. Not again inside `body`.
    public borrowing func withCaller<R: ~Copyable, E: Error>(
        _ context: inout Sleepable, _ body: (inout Caller, inout Sleepable) throws(E) -> R
    ) throws(E) -> R {
        try caller.withValue { (caller) throws(E) -> R in
            caller.refresh(&context)
            return try body(&caller, &context)
        }
    }

    /// The format of what it runs. Nothing is lent.
    private var format: ProgramFormat { Processes.format(of: caller.withValue { $0.contract }) }

    /// Steps 3 to 9 of a system call.
    borrowing func enterSystemCall(_ context: inout Sleepable) {
        let enter = format.systemCall
        let ending = withCaller(&context) { caller, context in enter(self, &caller, &context) }
        switch ending {
        case .none: break
        case .thread: _ = exitThread(&context)
        case .process(let status): endProcess(status, &context)
        }
    }

    /// `_exit`: leaves the note and asks itself to end. The way back does the rest.
    public borrowing func endProcess(_ status: ExitStatus, _ context: inout Sleepable) {
        locked(&context) { state, name, _ in
            name.withObject(&state) { thread, state in
                thread.share.withValue(&state) { if $0.note == nil { $0.note = .process(status) } }
            }
        }
        setOwnAttention(.end)
    }
}

// MARK: The list

extension ProcessState {
    /// Puts a thread on the list, which takes a reference of its own, and marks it with the
    /// end that is under way. A stop or a gathering at the boundary it asks itself for, in
    /// `startRunning`. One whose `Thread` cannot be made is taken off with `takeOffList`.
    public mutating func add(_ thread: borrowing Ref<ProgramThread>) {
        let name = ListedThread(thread, &self)
        let isEnding = gathering?.kind == .end
        var next = exchange(&threads.first, with: thread.share())
        thread.object.share.withValue(&self) { share in
            share.myself = name
            share.isEnding = isEnding
            share.next = next.take()
        }
        threads.count += 1
    }
}

extension ProcessState: ThreadsTarget {
    private mutating func withShare<R>(of name: ListedThread, _ body: (inout ThreadShare) -> R) -> R {
        name.withObject(&self) { thread, state in thread.share.withValue(&state) { body(&$0) } }
    }

    public mutating func storeStopped(_ isStopped: Bool, of name: ListedThread) {
        withShare(of: name) { $0.isStopped = isStopped }
    }

    public mutating func storeEnding(of name: ListedThread) { withShare(of: name) { $0.isEnding = true } }

    public mutating func noteKind(of name: ListedThread) -> EndingKind? {
        switch withShare(of: name, { $0.note }) {
        case .thread: .thread
        case .process: .process
        case nil: nil
        }
    }

    public mutating func noteKilled(by signal: Signal, hasCore: Bool, of name: ListedThread) {
        withShare(of: name) { $0.note = .process(.killed(signal, hasCore: hasCore)) }
    }

    public mutating func noteThreadExit(of name: ListedThread) { withShare(of: name) { $0.note = .thread } }

    public mutating func takeMaskBefore(of name: ListedThread) -> SignalSet? {
        withShare(of: name) { share in
            let mask = share.signals.maskBefore
            share.signals.maskBefore = nil
            share.signals.callEndsByHandler = false
            return mask
        }
    }

    public mutating func unlink(_ name: ListedThread) {
        var next: Ref<ProgramThread>? = nil
        withShare(of: name) { next = $0.next.take() }
        // The list's reference to it goes where the one to the next one comes. It is never
        // the last: the running thread has its object, and a maker its own.
        if threads.first?.object.serial == name.serial {
            threads.first = next.take()
        } else {
            var at = firstThread()
            while let before = at {
                if withShare(of: before, { $0.next?.object.serial == name.serial }) {
                    withShare(of: before) { $0.next = next.take() }
                    break
                }
                at = thread(after: before)
            }
        }
        threads.count -= 1
    }
}

// MARK: The kernel's host

extension ProgramThread: ThreadHost {
    public typealias Target = ProcessState

    private borrowing func listed(_ state: inout ProcessState) -> ListedThread {
        guard let name = share.withValue(&state, { $0.myself }) else { panic("a thread is not on its list") }
        return name
    }

    public borrowing func locked<R>(
        _ context: inout Sleepable, _ body: (inout ProcessState, ListedThread, inout Spinning) -> R
    ) -> R {
        process.object.state.withLock(&context) { state, spinning in
            let name = listed(&state)
            return body(&state, name, &spinning)
        }
    }

    public borrowing func lockedWithTree<R>(
        _ context: inout Sleepable,
        _ body: (SignalCondition, inout ProcessState, ListedThread, inout Spinning) -> R
    ) -> R {
        processTree.value.withLock(&context) { tree, spinning in
            let outside = tree.outside(ProcessRef(process, &tree))
            return process.object.state.withLock(&spinning) { state, inner in
                let name = listed(&state)
                return body(outside, &state, name, &inner)
            }
        }
    }

    public borrowing func wake(_ list: ProcessList, _ target: inout ProcessState, _ spinning: inout Spinning) {
        switch list {
        case .gathered: process.object.gathered.wakeAll(&target, &spinning)
        case .resumed: process.object.resumed.wakeAll(&target, &spinning)
        }
    }

    public borrowing func sleep(
        on list: ProcessList, endsForEnd: Bool, _ context: inout Sleepable,
        _ isDone: (inout ProcessState, ListedThread, inout Spinning) -> Bool
    ) -> Bool {
        switch list {
        case .gathered: sleep(process.object.gathered, "gather", endsForEnd, &context, isDone)
        case .resumed: sleep(process.object.resumed, "suspend", endsForEnd, &context, isDone)
        }
    }

    private borrowing func sleep(
        _ list: borrowing StateWaitList, _ reason: StaticString, _ endsForEnd: Bool, _ context: inout Sleepable,
        _ isDone: (inout ProcessState, ListedThread, inout Spinning) -> Bool
    ) -> Bool {
        do throws(WaitEnd) {
            try process.object.state.wait(
                on: list, &context, reason: reason, deadline: nil, endsFor: endsForEnd ? .end : .never
            ) { state, spinning -> Void? in
                let name = listed(&state)
                return isDone(&state, name, &spinning) ? () : nil
            }
            return true
        } catch {
            return false
        }
    }

    public borrowing func tellOfStop(_ context: inout Sleepable) {
        processTree.value.withLock(&context) { tree, spinning in
            tree.tellOfStop(ProcessRef(process, &tree), &spinning)
        }
    }

    public borrowing func ownAttention() -> Attention { Core.ownAttention() }
    public borrowing func setOwnAttention(_ bits: Attention) { Core.setOwnAttention(bits) }
    public borrowing func clearOwnAttention(_ bits: Attention) { Core.clearOwnAttention(bits) }

    public borrowing func leaveMemory() { leaveProgramMemory() }
    public borrowing func release(_ context: inout Sleepable) {
        caller.withValue { $0.empty(&context) }
        format.released(self, &context)
    }

    public borrowing func deliver(_ taken: TakenSignal, _ context: inout Sleepable) {
        format.deliver(self, taken, &context)
    }

    public borrowing func exit(_ context: inout Sleepable) {
        let note = locked(&context) { state, name, _ in
            name.withObject(&state) { thread, state in thread.share.withValue(&state) { $0.note } }
        }
        guard case .process(let status) = note else { panic("an exit without its note") }
        // Now, so that the last uses of the files and the memory are the process's own.
        caller.withValue { $0.empty(&context) }
        // Stock's panic, before anything of it is gone.
        if process.object.id == 1 { panic("init has exited") }
        exitInOrder(status, &context)
    }
}

extension ProgramThread: ProgramObject {
    public static func lookAtAttention(_ object: borrowing ProgramThread, _ context: inout Sleepable) -> Look {
        object.lookAtAttention(&context)
    }

    public static func returnToUser(_ object: borrowing ProgramThread, _ context: inout Sleepable) -> Boundary {
        object.returnToUser(&context)
    }

    public static func trapped(
        _ object: borrowing ProgramThread, _ trap: Trap, _ refusal: FaultRefusal?, _ context: inout Sleepable
    ) {
        object.format.trapped(object, trap, refusal, &context)
    }
}
