// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Vfs

// Exit, from step 2 on (docs/lld/process-lifecycle.md, Exit). Their order is in
// ExitSteps.swift.

/// What the terminal does when a process that may lead a session exits: stock's `killjobc`.
/// The layer of the terminals stands above this one, so it gives the function at boot.
private struct SessionEnd {
    let run: @convention(thin) (borrowing Ref<Process>, inout Sleepable) -> Void
}

private let sessionEnd = Late<SessionEnd>()

/// Once, before there is a terminal. `EBUSY` for a second time.
public func setSessionEnd(
    _ run: @escaping @convention(thin) (borrowing Ref<Process>, inout Sleepable) -> Void
) throws(Errno) {
    try sessionEnd.start(SessionEnd(run: run))
}

extension Process {
    /// Lets go of its descriptor table and directories. The last use closes the files. Also
    /// for a child that fork gives up.
    @inline(never) borrowing func endFiles(_ context: inout Sleepable) {
        var files: Use<DescriptorTable>? = nil
        var directories: Use<Directories>? = nil
        state.withLock(&context) { state, _ in
            files = state.files.take()
            directories = state.directories.take()
        }
        files.take()?.end(&context)
        directories.take()?.end(&context)
    }

    /// Lets go of its memory. No thread of it has the space loaded.
    @inline(never) borrowing func endSpace(_ context: inout Sleepable) {
        let space = state.withLock(&context) { state, _ in state.space.take() }
        space?.end(&context)
    }

    /// Lets go of the files that it runs and the limits.
    @inline(never) borrowing func endRest(_ context: inout Sleepable) {
        var text: RunningFile? = nil
        var interpreter: RunningFile? = nil
        var limits: Ref<Limits>? = nil
        state.withLock(&context) { state, _ in
            text = state.image.text.take()
            interpreter = state.image.interpreter.take()
            limits = state.limits.take()
        }
        text.take()?.end(&context)
        interpreter.take()?.end(&context)
        _ = consume limits
    }
}

extension ProgramThread: ExitHost {
    public borrowing func stopTakingSignals(_ context: inout Sleepable) {
        processTree.value.withLock(&context) { tree, spinning in
            tree.beginExit(ProcessRef(process, &tree), &spinning)
        }
        // Step 3: M2 has no timers yet. They go here, since they post to the process.
    }

    public borrowing func closeFiles(_ context: inout Sleepable) {
        process.object.endFiles(&context)
        // Another thread may have dropped the last use of a file as it ended.
        finishDropped(&context)
    }

    public borrowing func giveBackMemory(_ context: inout Sleepable) {
        leaveProgramMemory()
        process.object.endSpace(&context)
    }

    public borrowing func letGoOfTheRest(_ context: inout Sleepable) { process.object.endRest(&context) }

    public borrowing func leaveTerminal(_ context: inout Sleepable) {
        if sessionEnd.isStarted { sessionEnd.value.run(process, &context) }
    }

    public borrowing func becomeZombie(_ status: ExitStatus, _ context: inout Sleepable) {
        processTree.value.withLock(&context) { tree, spinning in
            // Accounting of what it has used is M4's.
            tree.leaveAsZombie(ProcessRef(process, &tree), status: status, usage: ResourceUsage(), &spinning)
        }
    }
}
