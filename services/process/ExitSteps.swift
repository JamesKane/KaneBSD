// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Signals

// Steps 2 to 8 of exit, in their order (docs/lld/process-lifecycle.md, Exit), written
// against a world, so that the model checker runs the order. The kernel's steps are in
// Exit.swift. Step 1, and the thread's own end after step 8, are in ReturnToUser.swift.

/// A process whose one thread is taking it apart.
public protocol ExitHost: ~Copyable {
    /// Step 2: stage *exiting*, and its pending signals are thrown away.
    borrowing func stopTakingSignals(_ context: inout Sleepable)
    /// Step 4: its descriptor table and directories, and the ender has finished.
    borrowing func closeFiles(_ context: inout Sleepable)
    /// Step 5: the kernel's root, and then the use of the space ends.
    borrowing func giveBackMemory(_ context: inout Sleepable)
    /// Step 6: the text vnode and the limits.
    borrowing func letGoOfTheRest(_ context: inout Sleepable)
    /// If it leads a session with a terminal: what that needs of the terminal.
    borrowing func leaveTerminal(_ context: inout Sleepable)
    /// Step 8, `leaveAsZombie`: the parent is told, and a `vfork` parent woken.
    borrowing func becomeZombie(_ status: ExitStatus, _ context: inout Sleepable)

    // A requirement, so that a model can plant a bug in it. The default is `takeApart`.
    borrowing func exitInOrder(_ status: ExitStatus, _ context: inout Sleepable)
}

extension ExitHost where Self: ~Copyable {
    public borrowing func exitInOrder(_ status: ExitStatus, _ context: inout Sleepable) {
        takeApart(status, &context)
    }

    /// **No file is closed after the parent has been told**, and the memory is given back
    /// and the zombie there before a `vfork` parent is woken.
    public borrowing func takeApart(_ status: ExitStatus, _ context: inout Sleepable) {
        stopTakingSignals(&context)
        closeFiles(&context)
        giveBackMemory(&context)
        letGoOfTheRest(&context)
        leaveTerminal(&context)
        becomeZombie(status, &context)
    }
}
