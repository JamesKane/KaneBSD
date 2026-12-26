// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Security
import Signals
import Vfs

// A program that the kernel starts as a new process: process 1's, and the tests'. The
// process is made without memory, and its thread does what `execve` does, with arguments
// that are the kernel's.

/// What the new thread is to run.
private struct Order: ~Copyable {
    var source: ProgramSource
    var arguments: ProgramArguments
}

private struct Starting: Counted, ~Copyable {
    let references = RefCount()
    let thread: Ref<ProgramThread>
    let order: ThreadOwned<Order>
}

/// The status of a process whose program could not be started: stock's `init` says 127 of a
/// shell that it cannot run.
private var notStarted: ExitStatus { .exited(127) }

private enum StartedBody: ThreadBody {
    static func run(_ object: consuming Ref<Starting>, _ context: inout Sleepable) {
        programs.value.give(object.object.thread.share())
        object.object.order.adopt()
        let order = object.object.order.take()
        // Before the program runs: this function may not return.
        _ = consume object
        do throws(Errno) {
            giveUserRegisters(try UserRegisters())
            start(order, &context)
        } catch {
            _ = consume order
            _ = programs.value.withCurrent { $0.endProcess(notStarted, &context) }
        }
        enterProgram(consume context)
    }

    @inline(never) private static func start(_ order: consuming Order, _ context: inout Sleepable) {
        var given: Order? = consume order
        _ = programs.value.withCurrent { thread -> Void in
            thread.startRunning(&context)
            thread.withCaller(&context) { caller, context in
                guard let order = given.take() else { panic("a program is started twice") }
                let source = order.source
                let arguments = order.arguments
                // Nobody else is in the process.
                if !thread.gatherAtBoundary(&context) { panic("a new process is gathered by another") }
                do throws(Failure) {
                    _ = try thread.replaceImage(source, arguments, execveBounds, &caller, &context)
                } catch {
                    thread.endGathering(&context)
                    thread.endProcess(notStarted, &context)
                }
            }
        }
    }
}

/// Makes a child of `parent` with what `holdings` has, which runs the program of `source`
/// with `arguments`, and returns it. It runs from then on: a program that cannot be started
/// is a process that exits with 127. `number` is its process id, 0 for one that is free.
/// It begins with `ignoring` ignored. `EAGAIN`, `ENOMEM`.
@inline(never) public func startProgram(
    _ source: consuming ProgramSource, _ arguments: consuming ProgramArguments, as holdings: consuming FileCaller,
    childOf parent: borrowing Ref<Process>, number: Int32 = 0, ignoring: SignalSet = .none,
    _ context: inout Sleepable
) throws(Errno) -> Ref<Process> {
    var number = number
    var made: Ref<Process>? = nil
    do throws(Errno) {
        if number == 0 {
            try processTree.value.withLock(&context) { (tree, _) throws(Errno) in number = try tree.reserveId() }
        }
        do throws(Errno) {
            made = try newStarted(number, parent: parent.object.serial, holdings)
            try ignore(ignoring, in: made!, &context)
        } catch {
            processTree.value.withLock(&context) { tree, _ in tree.releaseId(number) }
            throw error
        }
    } catch {
        holdings.end(&context)
        throw error
    }
    holdings.end(&context)
    let child = made.take()!
    try run(child, Order(source: source, arguments: arguments), of: parent, &context)
    return child
}

@inline(never) private func newStarted(
    _ number: Int32, parent: UInt64, _ holdings: borrowing FileCaller
) throws(Errno) -> Ref<Process> {
    guard let record = Ref(SignalRecord(SignalInfo(.child, .exited), for: parent)) else { throw .ENOMEM }
    let links = ProcessLinks(parent: nil, reaper: nil, group: nil)
    let process = try Process(id: number, childSignal: record, links: links) {
        (serial) throws(Errno) in
        ProcessState(
            serial: serial, space: nil, files: holdings.files.share(), directories: holdings.directories.share(),
            limits: holdings.limits.share(), credential: holdings.credential.share(),
            signals: SignalState(try SignalActions()), contract: .freebsd)
    }
    guard let child = Ref(process) else { throw .ENOMEM }
    return child
}

/// The signals that the program begins with ignored.
private func ignore(
    _ signals: SignalSet, in process: borrowing Ref<Process>, _ context: inout Sleepable
) throws(Errno) {
    try process.object.state.withLock(&context) { (state, _) throws(Errno) in
        var left = signals
        while let signal = left.first {
            left.remove(signal)
            // Nothing is pending to be thrown away.
            _ = try state.signals.actions.set(SignalAction(handler: 1), for: signal, isFirstProcess: false)
        }
    }
}

/// The child's thread, the commit into the tree, and the thread's start.
@inline(never) private func run(
    _ child: borrowing Ref<Process>, _ order: consuming Order, of parent: borrowing Ref<Process>,
    _ context: inout Sleepable
) throws(Errno) {
    var given: Order? = consume order
    do throws(Errno) {
        let prepared = try prepare(StartedBody.self, ThreadName("program", Int(child.object.id)), priority: 120, &context)
        guard let thread = Ref(ProgramThread(id: prepared.id, of: child.share(), mask: .none)) else {
            prepared.discard(&context)
            throw .ENOMEM
        }
        guard let box = Ref(Starting(thread: thread.share(), order: ThreadOwned(given.take()!))) else {
            prepared.discard(&context)
            throw .ENOMEM
        }
        // Before the child can be seen, so that who sends to it then reaches the thread.
        thread.object.runs(as: prepared.ref)
        child.object.state.withLock(&context) { state, _ in state.add(thread) }
        let isMade = processTree.value.withLock(&context) { tree, spinning in
            let noted = tree.signalsNoted(by: ProcessRef(parent, &tree), &spinning)
            return tree.commitFork(child, of: ProcessRef(parent, &tree), noted: noted, &spinning)
        }
        if !isMade {
            child.object.state.withLock(&context) { state, _ in state.takeBack(thread) }
            prepared.discard(&context)
            throw .EAGAIN
        }
        prepared.start(box, &context)
    } catch {
        let number = child.object.id
        child.object.endFiles(&context)
        child.object.endSpace(&context)
        child.object.endRest(&context)
        processTree.value.withLock(&context) { tree, _ in tree.releaseId(number) }
        throw error
    }
}
