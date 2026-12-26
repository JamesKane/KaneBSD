// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import TmpFs
import Vfs

// Processes for the tests whose threads have a program's object. They are in the tree as
// children that a fork has committed, so that their exit is the kernel's own. ProgramTest.swift,
// UserModeTest.swift, ThreadsTest.swift and ForkTest.swift use them.

// MARK: Processes 0 and 1

private struct FirstProcesses: ~Copyable {
    let initial: Ref<Process>
}

private let firstProcesses = Late<FirstProcesses>()

/// A process that is *making*, for `commitFork` or `enterFirstProcess`.
@inline(never) func makeProcess(
    _ number: Int32, parent serial: UInt64, _ group: consuming Ref<ProcessGroup>?, _ top: borrowing Use<Vnode>
) throws(Errno) -> Ref<Process> {
    guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: serial)) else { throw .ENOMEM }
    let links = ProcessLinks(parent: nil, reaper: nil, group: group)
    let made = try Process(id: number, childSignal: record, links: links) {
        (serial) throws(Errno) in try newState(serial, top)
    }
    guard let process = Ref(made) else { throw .ENOMEM }
    return process
}

/// Forks `child`, which is made, from `parent`, with a signal to the parent's group looked for
/// by nobody.
@inline(never) private func commitTestChild(
    _ child: borrowing Ref<Process>, of parent: borrowing Ref<Process>, _ context: inout Sleepable
) {
    let isMade = processTree.value.withLock(&context) { tree, spinning in
        let noted = tree.signalsNoted(by: ProcessRef(parent, &tree), &spinning)
        return tree.commitFork(child, of: ProcessRef(parent, &tree), noted: noted, &spinning)
    }
    if !isMade { panic("a signal comes to a test's group") }
}

@inline(never) private func makeFirstProcesses(_ context: inout Sleepable) throws(Errno) {
    let mount = try mountTmpFs(Options(), on: nil, number: 95, &context)
    let top: Use<Vnode>
    do throws(Errno) {
        top = try tmpFsRoot(mount.object, &context)
    } catch {
        panic("a test's mount has no root: error \(error.rawValue)")
    }
    guard let session = Ref(Session(id: 0)), let group = Ref(ProcessGroup(id: 0, session: session.share()))
    else { throw .ENOMEM }
    let zero = try makeProcess(0, parent: 0, nil, top)
    processTree.value.withLock(&context) { tree, spinning in tree.enterFirstProcess(zero, group, &spinning) }
    var number: Int32 = 0
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in number = try tree.reserveId() }
    if number != 1 { panic("process 1 gets another number") }
    let initial = try makeProcess(number, parent: zero.object.serial, nil, top)
    commitTestChild(initial, of: zero, &context)
    try processTree.value.withLock(&context) { (tree, _) throws(Errno) in
        try tree.acquireReaper(ProcessRef(initial, &tree))
    }
    // They have no threads, and keep nothing that hangs on a mount.
    empty(zero, &context)
    empty(initial, &context)
    top.end(&context)
    finishDropped(&context)
    do throws(Errno) {
        try removeMount(mount, isForced: true, &context)
    } catch {
        panic("a test's mount stays: error \(error.rawValue)")
    }
    try firstProcesses.start(FirstProcesses(initial: initial))
}

/// Process 1, which whoever asks first makes with process 0, and they stay: the tree cannot
/// lose them.
@inline(never) func initialProcess(_ context: inout Sleepable) throws(Errno) -> Ref<Process> {
    if !firstProcesses.isStarted { try makeFirstProcesses(&context) }
    return firstProcesses.value.initial.share()
}

// MARK: Others

/// What processes are made of: a filesystem for their directories.
struct TestProcesses: ~Copyable {
    let mount: Ref<Mount>
    let top: Use<Vnode>

    init(mountNumber: UInt64, _ context: inout Sleepable) throws(Errno) {
        _ = try initialProcess(&context)
        // Locals first: Swift cannot end a value that is half made.
        let mount = try mountTmpFs(Options(), on: nil, number: mountNumber, &context)
        let top: Use<Vnode>
        do throws(Errno) {
            top = try tmpFsRoot(mount.object, &context)
        } catch {
            panic("a test's mount has no root: error \(error.rawValue)")
        }
        self.mount = mount
        self.top = top
    }

    /// One that is alive, the child of `parent`, or of process 1.
    @inline(never) borrowing func process(_ parent: ProcessRef?, _ context: inout Sleepable) throws(Errno) -> Ref<Process> {
        let forker: Ref<Process>
        if let parent {
            forker = processTree.value.withLock(&context) { tree, _ in parent.reference(&tree) }
        } else {
            forker = try initialProcess(&context)
        }
        var number: Int32 = 0
        try processTree.value.withLock(&context) { (tree, _) throws(Errno) in number = try tree.reserveId() }
        let process: Ref<Process>
        do throws(Errno) {
            process = try makeProcess(number, parent: forker.object.serial, nil, top)
        } catch {
            processTree.value.withLock(&context) { tree, _ in tree.releaseId(number) }
            throw error
        }
        commitTestChild(process, of: forker, &context)
        return process
    }

    consuming func end(_ context: inout Sleepable) {
        top.end(&context)
        finishDropped(&context)
        do throws(Errno) {
            try removeMount(mount, isForced: true, &context)
        } catch {
            panic("a test's mount stays: error \(error.rawValue)")
        }
    }
}

/// Ends a test's process once its threads are gone, if they have not, and collects it.
/// Returns how it exited.
@discardableResult
@inline(never) func endProcess(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> ExitStatus {
    if process.object.stage == .alive {
        exitStage(process, &context)
        empty(process, &context)
        processTree.value.withLock(&context) { tree, spinning in
            tree.leaveAsZombie(
                ProcessRef(process, &tree), status: .exited(0), usage: ResourceUsage(), &spinning)
        }
    }
    return collectProcess(process, &context)
}

/// `wait` by its parent for a zombie.
@inline(never) func collectProcess(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> ExitStatus {
    var held: Ref<Process>? = nil
    var status: ExitStatus? = nil
    processTree.value.withLock(&context) { tree, _ in
        let parent = process.object.links.withValue(&tree) { $0.parent }
        if let parent { held = parent.reference(&tree) }
        status = process.object.links.withValue(&tree) { $0.ended?.status }
    }
    guard let parent = held.take(), let status else { panic("a test's process is no zombie") }
    var report = ChildReport()
    let pid = WaitSelection(kind: WaitSelection.processKind, id: Int64(process.object.id))
    do throws(Failure) {
        if !(try waitForChild(of: parent, pid, .exited | .noHang, &report, &context)) {
            panic("a test's zombie is not found")
        }
    } catch {
        panic("a test's wait fails")
    }
    return status
}

/// Step 2 of exit, for a process whose threads are not there: it takes no more signals, and
/// those that are pending are thrown away.
@inline(never) func exitStage(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, spinning in tree.beginExit(ProcessRef(process, &tree), &spinning) }
}

/// A thread on the process's list, with no `Thread` yet.
@inline(never) func newProgramThread(
    _ id: Int32, of process: borrowing Ref<Process>, mask: SignalSet = .none, _ context: inout Sleepable
) throws(Errno) -> Ref<ProgramThread> {
    guard let thread = Ref(ProgramThread(id: id, of: process.share(), mask: mask)) else { throw .ENOMEM }
    process.object.state.withLock(&context) { state, _ in state.add(thread) }
    return thread
}

func processReference(_ process: borrowing Ref<Process>, _ context: inout Sleepable) -> ProcessRef {
    processTree.value.withLock(&context) { tree, _ in ProcessRef(process, &tree) }
}

/// The signals get handlers, which calls go on after.
func catchSignals(
    _ signals: SignalSet, _ flags: SignalFlags = .restart, in process: borrowing Ref<Process>,
    _ context: inout Sleepable
) {
    process.object.state.withLock(&context) { state, _ in
        var left = signals
        while let signal = left.first {
            left.remove(signal)
            do throws(Errno) {
                let thrown = try state.signals.actions.set(
                    SignalAction(handler: 0x1000, flags: flags), for: signal, isFirstProcess: false)
                state.throwAwayEverywhere(thrown)
            } catch {
                panic("a test sets an action that there is not")
            }
        }
    }
}

/// Sends a signal to a process, or to its thread with this number.
func sendSignal(_ signal: Signal, to member: ProcessRef, thread: Int32? = nil, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, spinning in
        do throws(Errno) {
            try tree.postSignal(SignalInfo(signal, .user), to: member, thread: thread, &spinning)
        } catch {
            panic("a test's signal is refused")
        }
    }
}

/// Asks the process's thread with this number to end, as a gathering asks the others.
func askToEnd(_ number: Int32, of process: borrowing Ref<Process>, _ context: inout Sleepable) {
    process.object.state.withLock(&context) { state, spinning in
        guard let name = state.threadNumbered(number) else { return }
        state.storeEnding(of: name)
        state.ask(name, .end, &spinning)
    }
}

/// What the zones and the frames have out, without what stays for them.
func outstandingOfProcesses() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

/// What the zones and frames have out, once what ended threads leave behind has gone: a
/// thread's stack and record go only after it, and a zombie is collected before its thread
/// has ended. A count taken earlier is too high, and what follows seems to have freed more.
func settled(_ context: inout Sleepable) -> (frames: UInt64, items: UInt64) {
    var last = outstandingOfProcesses()
    var same = 0
    for _ in 0..<500 {
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
        finishDropped(&context)
        let now = outstandingOfProcesses()
        same = now.frames == last.frames && now.items == last.items && reapedThreads() >= endedThreads() ? same + 1 : 0
        last = now
        if same == 5 { break }
    }
    return last
}

/// Whether that comes back to what it was, once the reaper and the ender are done.
func isNothingLeft(_ before: (frames: UInt64, items: UInt64), _ context: inout Sleepable) -> Bool {
    var after = before
    for _ in 0..<200 {
        finishDropped(&context)
        after = outstandingOfProcesses()
        if after.frames == before.frames && after.items == before.items { return true }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 100, &context)
    }
    log("    left: \(after.frames) frames and \(after.items) items, before \(before.frames) and \(before.items)")
    return false
}
