// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The commit of `execve`, its step 7, in its order (docs/lld/process-lifecycle.md, Execve),
// written against a world, so that the model checker runs these steps against `_exit`, a
// second `execve`, `fork` and the parent of `vfork`. The kernel's are in Execve.swift.

/// A thread that has made its new program and now puts it in the old one's place. It has
/// gathered the others at the boundary.
public protocol ExecveHost: ThreadHost, ~Copyable {
    /// What was made before the commit, and takes what the old program had.
    associatedtype NewProgram: ~Copyable

    /// The new space goes into the process's place, and its root is loaded.
    borrowing func takeNewMemory(_ new: inout NewProgram, _ context: inout Sleepable)
    /// Descriptors, actions, credential, name. False when there is no memory for a table of
    /// its own, and then the process is to be killed.
    borrowing func takeNewState(_ new: inout NewProgram, _ context: inout Sleepable) -> Bool
    /// The parent of a `vfork` goes on: the memory is its own again.
    borrowing func giveMemoryBack(_ context: inout Sleepable)
    /// The old space's use and the old text vnode's end.
    borrowing func endOldProgram(_ new: inout NewProgram, _ context: inout Sleepable)

    // A requirement, so that a model can plant a bug in it. The default is `takeOver`.
    borrowing func commitInOrder(_ new: inout NewProgram, _ context: inout Sleepable) -> Bool
}

extension ExecveHost where Self: ~Copyable {
    public borrowing func commitInOrder(_ new: inout NewProgram, _ context: inout Sleepable) -> Bool {
        takeOver(&new, &context)
    }

    /// **The others are gone before anything changes**, the new memory is in place before the
    /// parent of `vfork` goes on, and the old one's use ends last. The gathering is over on
    /// return. False: the process is to be killed.
    public borrowing func takeOver(_ new: inout NewProgram, _ context: inout Sleepable) -> Bool {
        endOthers(&context)
        takeNewMemory(&new, &context)
        let isWhole = takeNewState(&new, &context)
        giveMemoryBack(&context)
        lookForSignals(&context)
        endOldProgram(&new, &context)
        return isWhole
    }

    /// What is pending is looked at on the way to the new program: a `vfork` child that was
    /// borrowing did not act on stops.
    public borrowing func lookForSignals(_ context: inout Sleepable) {
        locked(&context) { target, name, spinning in target.lookAgain(name, &spinning) }
    }
}
