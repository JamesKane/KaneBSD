// SPDX-License-Identifier: BSD-2-Clause
import Core
import TmpFs
import KernelFoundation
import Processes
import Security
import Signals
import Synchronization
import Vfs

// The shared types of processes (docs/lld/process-lifecycle.md, The parts): what guards what,
// the wait lists, and that nothing is left of a process. The tree's own work has its tests
// with it.

private func outstanding() -> (frames: UInt64, items: UInt64) {
    var items: UInt64 = 0
    forEachZone { name, counts, _ in
        // The magazines are the allocator's own, and it keeps them.
        if name.utf8CodeUnitCount != 9 { items &+= counts.allocations &- counts.frees }
    }
    return (outstandingFrames() - 4 * UInt64(cachedStacks()) - pageTableFrames(), items)
}

private func milliseconds(_ count: UInt64) -> UInt64 { platform.value.now() &+ platform.value.frequency / 1000 * count }

private func newRecord(for process: UInt64) throws(Errno) -> Ref<SignalRecord> {
    guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: process)) else { throw .ENOMEM }
    return record
}

@inline(never) func newState(_ serial: UInt64, _ top: borrowing Use<Vnode>) throws(Errno) -> ProcessState {
    let caller = try rootCaller(top, try newDescriptorTable())
    let space = try AddressSpace.make(MapLayout(first: 1, end: AddressSpace.endPage, text: 0x400, heapEnd: 0x600))
    return ProcessState(
        serial: serial, space: space, files: caller.files.share(), directories: caller.directories.share(),
        limits: caller.limits.share(), credential: caller.credential.share(), signals: SignalState(try SignalActions()),
        contract: .test)
}

/// A process that is alive, first in the tree, and a child of `parentRef`.
@inline(never) private func newProcess(
    _ id: Int32, _ parentRef: ProcessRef?, _ group: borrowing Ref<ProcessGroup>, _ top: borrowing Use<Vnode>,
    _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    let links = ProcessLinks(parent: parentRef, reaper: parentRef, group: group.share())
    let made = try Process(id: id, childSignal: try newRecord(for: parentRef?.serial ?? 0), links: links) {
        (serial) throws(Errno) in try newState(serial, top)
    }
    guard let process = Ref(made) else { throw .ENOMEM }
    processTree.value.withLock(&context) { tree, spinning in
        var next = exchange(&tree.first, with: process.share())
        tree.count += 1
        process.object.links.withValue(&tree) { $0.nextInTree = next.take() }
        if let parentRef {
            let mine = ProcessRef(process, &tree)
            parentRef.withObject(&tree) { parent, tree in
                parent.links.withValue(&tree) { $0.firstChild = mine }
            }
        }
        process.object.state.withLock(&spinning) { state, _ in process.object.advance(to: .alive, &tree, &state) }
    }
    return process
}

/// What exit gives back, which may sleep.
@inline(never) func empty(_ process: borrowing Ref<Process>, _ context: inout Sleepable) {
    let space = process.object.state.withLock(&context) { state, _ in state.space.take() }
    let files = process.object.state.withLock(&context) { state, _ in state.files.take() }
    let directories = process.object.state.withLock(&context) { state, _ in state.directories.take() }
    space?.end(&context)
    files?.end(&context)
    directories?.end(&context)
}

private struct Waiter: Counted, ~Copyable {
    let references = RefCount()
    let parent: Ref<Process>
    let status = Atomic<Int>(-1)
}

/// `wait4` in small: sleeps on its process's own list under the tree's lock, and takes the
/// zombie out of the tree there.
private enum WaitForChild: ThreadBody {
    static func run(_ object: consuming Ref<Waiter>, _ context: inout Sleepable) {
        let parent = object.object.parent.share()
        do throws(Errno) {
            let status = try processTree.value.wait(
                on: parent.object.children, &context, reason: "wait", deadline: milliseconds(5000)
            ) { tree, spinning in collect(parent.object, &tree, &spinning) }
            if case .exited(let number) = status { object.object.status.store(Int(number), ordering: .releasing) }
        } catch {}
    }
}

private func collect(_ parent: borrowing Process, _ tree: inout ProcessTree, _ spinning: inout Spinning) -> ExitStatus? {
    guard let child = parent.links.withValue(&tree, { $0.firstChild }) else { return nil }
    let process = child.reference(&tree)
    guard let ended = process.object.links.withValue(&tree, { $0.ended }) else { return nil }
    process.object.state.withLock(&spinning) { state, _ in process.object.advance(to: .gone, &tree, &state) }
    parent.links.withValue(&tree) { $0.firstChild = nil }
    leave(process.object, &tree)
    return ended.status
}

/// Takes the newest process out of the tree, with the tree's reference.
private func leave(_ process: borrowing Process, _ tree: inout ProcessTree) {
    var next = process.links.withValue(&tree) { links in
        links.group = nil
        return links.nextInTree.take()
    }
    let mine = exchange(&tree.first, with: next.take())
    tree.count -= 1
    _ = consume mine
}

private func become(_ stage: ProcessStage, _ process: borrowing Process, _ context: inout Sleepable) {
    processTree.value.withLock(&context) { tree, spinning in
        process.state.withLock(&spinning) { state, _ in process.advance(to: stage, &tree, &state) }
    }
}

@inline(never) private func familyWaits(_ top: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Errno) -> Bool {
    guard let session = Ref(Session(id: 1)), let group = Ref(ProcessGroup(id: 1, session: session.share())) else { throw .ENOMEM }
    let others = processTree.value.withLock(&context) { tree, _ in tree.count }
    let parent = try newProcess(1, nil, group, top, &context)
    let isRight = try childEnds(parent, group, top, &context)
    become(.exiting, parent.object, &context)
    empty(parent, &context)
    become(.zombie, parent.object, &context)
    become(.gone, parent.object, &context)
    let left = processTree.value.withLock(&context) { tree, _ in
        leave(parent.object, &tree)
        return tree.count
    }
    return isRight && left == others
}

@inline(never) private func childEnds(
    _ parent: borrowing Ref<Process>, _ group: borrowing Ref<ProcessGroup>, _ top: borrowing Use<Vnode>,
    _ context: inout Sleepable
) throws(Errno) -> Bool {
    let parentRef = processTree.value.withLock(&context) { tree, _ in ProcessRef(parent, &tree) }
    let child = try newProcess(2, parentRef, group, top, &context)
    var isRight = child.object.stage == .alive && child.object.serial > parent.object.serial

    // Its thread is on the list, and its mask never has SIGKILL.
    if let thread = Ref(ProgramThread(id: 100_001, of: child.share(), mask: .all)) {
        child.object.state.withLock(&context) { state, _ in
            state.threads.first = thread.share()
            state.threads.count = 1
            let mask = thread.object.share.withValue(&state) { $0.signals.mask }
            isRight = isRight && !mask.contains(.kill) && mask.contains(.child)
        }
        // The list's reference goes, as when the thread ends.
        let listed = child.object.state.withLock(&context) { state, _ -> Ref<ProgramThread>? in
            state.threads.count = 0
            return state.threads.first.take()
        }
        _ = consume listed
    }

    // The record about the child goes from its parent's lock to another's, and back.
    let record = child.object.childSignal.share()
    parent.object.state.withLock(&context) { state, _ in record.object.pass(&state, to: child.object.serial) }
    child.object.state.withLock(&context) { state, _ in record.object.pass(&state, to: parent.object.serial) }

    guard let waiter = Ref(Waiter(parent: parent.share())) else { throw .ENOMEM }
    let handle = try spawn(WaitForChild.self, waiter.share(), "wait4", priority: 120, &context)
    sleepThread(until: milliseconds(2), &context)
    become(.exiting, child.object, &context)
    empty(child, &context)
    isRight = isRight && waiter.object.status.load(ordering: .acquiring) == -1
    processTree.value.withLock(&context) { tree, spinning in
        child.object.state.withLock(&spinning) { state, _ in child.object.advance(to: .zombie, &tree, &state) }
        child.object.links.withValue(&tree) {
            $0.ended = Ended(status: .exited(42), own: ResourceUsage(), children: ResourceUsage())
        }
        parent.object.children.wakeAll(&tree, &spinning)
    }
    handle.join(&context)
    return isRight && waiter.object.status.load(ordering: .acquiring) == 42 && child.object.stage == .gone
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testProcesses(_ context: inout Sleepable) {
    var isRefused = false
    do throws(Errno) {
        // The boot has made it.
        do throws(Errno) { try startProcessTree() } catch { isRefused = error == .EBUSY }
        report("there is one tree of processes", isRefused)
        let mount = try mountTmpFs(Options(), on: nil, number: 90, &context)
        let top = try tmpFsRoot(mount.object, &context)
        // Once to fill what stays, such as the zones' first pages.
        var isRight = try familyWaits(top, &context)
        finishDropped(&context)
        while reapedThreads() < endedThreads() { sleepThread(until: milliseconds(1), &context) }
        let before = outstanding()
        for _ in 0..<50 { if try !familyWaits(top, &context) { isRight = false } }
        report("a parent waits for its child", isRight)
        var after = before
        for _ in 0..<200 {
            finishDropped(&context)
            after = outstanding()
            if after.frames == before.frames && after.items == before.items { break }
            sleepThread(until: milliseconds(10), &context)
        }
        report("nothing is left of a process", after.frames == before.frames && after.items == before.items)
        top.end(&context)
        finishDropped(&context)
        try removeMount(mount, isForced: true, &context)
    } catch {
        log("    error \(error.rawValue)")
        report("processes", false)
    }
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }
