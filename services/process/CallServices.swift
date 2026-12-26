// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Signals
import Synchronization

// What system calls ask of the running thread's own process (docs/lld/syscall-path.md).

/// `tracing` of a process that is made from now on: not 0 when the boot asks for every
/// program's calls to be logged.
public let tracingOfNewProcesses = Atomic<UInt64>(0)

extension Caller {
    /// `getppid`: 0 for a process without a parent.
    public borrowing func parentId(_ context: inout Sleepable) -> Int32 {
        processTree.value.withLock(&context) { tree, _ in
            guard let parent = process.object.links.withValue(&tree, { $0.parent }) else { return 0 }
            return tree.number(of: parent)
        }
    }

    /// `issetugid`.
    public borrowing func hasChangedIdentity(_ context: inout Sleepable) -> Bool {
        process.object.state.withLock(&context) { state, _ in state.hasChangedIdentity }
    }

    /// The program's name, for the log: `p_comm`, and zeros.
    public borrowing func programName(_ context: inout Sleepable) -> InlineArray<20, UInt8> {
        process.object.state.withLock(&context) { state, _ in state.image.name }
    }

    /// A signal that the running thread's own call raises, such as `SIGSYS`: stock's
    /// `tdsignal`.
    public borrowing func raise(_ signal: Signal, _ context: inout Sleepable) {
        let thread = thread
        processTree.value.withLock(&context) { tree, spinning in
            do throws(Errno) {
                try tree.postSignal(SignalInfo(signal, .none), to: ProcessRef(process, &tree), thread: thread, &spinning)
            } catch {
                panic("a thread's signal to itself is refused")
            }
        }
    }

    /// `cap_enter`, for the thread that calls. A call that has begun keeps its credential, so
    /// the other threads are brought out of theirs first. The next call of each sees it.
    public borrowing func enterCapabilityMode(
        _ thread: borrowing ProgramThread, _ context: inout Sleepable
    ) throws(Failure) {
        if !thread.gatherAtBoundary(&context) { throw .interrupted(restart: true) }
        var refusal: Errno? = nil
        do throws(Errno) {
            try enterAlone(&context)
        } catch {
            refusal = error
        }
        thread.endGathering(&context)
        if let refusal { throw .errno(refusal) }
    }

    /// Nobody else changes the credential meanwhile: only the process's own threads do.
    private borrowing func enterAlone(_ context: inout Sleepable) throws(Errno) {
        let old = process.object.state.withLock(&context) { state, _ in state.credential.share() }
        guard let made = Ref(try old.object.enteringCapabilityMode()) else { throw .ENOMEM }
        var new: Ref<Credential>? = made
        process.object.state.withLock(&context) { state, _ in
            state.credential = new.take()!
            process.object.lentHasChanged(&state)
        }
    }
}
