// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import TmpFs
import Vfs

// Processes for the tests whose threads have a program's object. They are alive, and in no
// list of the tree. ProgramTest.swift, UserModeTest.swift and ThreadsTest.swift use them.

/// What processes are made of: a filesystem for their directories, and a group.
struct TestProcesses: ~Copyable {
    let mount: Ref<Mount>
    let top: Use<Vnode>
    let group: Ref<ProcessGroup>

    init(mountNumber: UInt64, _ context: inout Sleepable) throws(Errno) {
        // Locals first: Swift cannot end a value that is half made.
        guard let session = Ref(Session(id: 3)), let group = Ref(ProcessGroup(id: 3, session: session.share())) else {
            throw .ENOMEM
        }
        let mount = try mountTmpFs(Options(), on: nil, number: mountNumber, &context)
        let top: Use<Vnode>
        do throws(Errno) {
            top = try tmpFsRoot(mount.object, &context)
        } catch {
            panic("a test's mount has no root: error \(error.rawValue)")
        }
        self.mount = mount
        self.top = top
        self.group = group
    }

    /// One that is alive, with this parent.
    @inline(never) borrowing func process(
        _ id: Int32, _ parent: ProcessRef?, _ context: inout Sleepable
    ) throws(Errno) -> Ref<Process> {
        guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: parent?.serial ?? 0)) else {
            throw .ENOMEM
        }
        let links = ProcessLinks(parent: parent, reaper: parent, group: group.share())
        let made = try Process(id: id, childSignal: record, links: links) {
            (serial) throws(Errno) in try newState(serial, top)
        }
        guard let process = Ref(made) else { throw .ENOMEM }
        processTree.value.withLock(&context) { tree, spinning in
            process.object.state.withLock(&spinning) { state, _ in process.object.advance(to: .alive, &tree, &state) }
        }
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

/// Gives back what a test's process has, once its threads are gone.
@inline(never) func endProcess(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    exitStage(process, &context)
    empty(process, &context)
}

/// Step 2 of exit: it takes no more signals, and those that are pending are thrown away.
@inline(never) func exitStage(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, spinning in
        process.object.state.withLock(&spinning) { state, _ in
            if process.object.stage == .alive { process.object.advance(to: .exiting, &tree, &state) }
            state.flushSignals()
        }
    }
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
