// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Signals

// `thr_new`, `thr_suspend` and `thr_wake` (sys/kern/kern_thr.c). The frame that a new thread
// begins with is the contract's, in L6.

/// Stock's `kern.threads.max_threads_per_proc`.
private var mostThreads: Int { 1500 }

extension ProgramThread {
    private borrowing func isFull(_ context: inout Sleepable) -> Bool {
        process.object.state.withLock(&context) { state, _ in state.threads.count >= mostThreads }
    }

    /// Another thread of the caller's process, which begins with `frame`, the caller's
    /// floating point state and its signal mask. `publish` is given its number before it
    /// runs, to put it where the program asks. `EPROCLIM`, `ENOMEM`, and what `publish`
    /// throws, and then there is no thread.
    @inline(never) public borrowing func createThread(
        _ frame: borrowing UserFrame, threadPointer: UInt64?, _ context: inout Sleepable,
        _ publish: (Int32, inout Sleepable) throws(Errno) -> Void
    ) throws(Errno) {
        if isFull(&context) { throw .EPROCLIM }
        var registers = try UserRegisters()
        copyOwnUserRegisters(into: &registers)
        let prepared = try prepare(
            ForkedBody<ForkedProgram>.self, ThreadName("thread", Int(process.object.id)), priority: 120, &context)
        do throws(Errno) {
            try publish(prepared.id, &context)
        } catch {
            prepared.discard(&context)
            throw error
        }
        var mask = SignalSet.none
        locked(&context) { state, name, _ in mask = state.standing(of: name).mask }
        guard let thread = Ref(ProgramThread(id: prepared.id, of: process.share(), mask: mask)) else {
            prepared.discard(&context)
            throw .ENOMEM
        }
        guard let box = Ref(ForkStart(thread: thread.share(), frame: frame.copy(), registers: ThreadOwned(registers),
                                      threadPointer: threadPointer)) else {
            prepared.discard(&context)
            throw .ENOMEM
        }
        // Before it can be seen, so that who sends to it then reaches it.
        thread.object.runs(as: prepared.ref)
        let isAdded = process.object.state.withLock(&context) { state, _ -> Bool in
            if state.threads.count >= mostThreads { return false }
            state.add(thread)
            return true
        }
        if !isAdded {
            prepared.discard(&context)
            throw .EPROCLIM
        }
        prepared.start(box, &context)
    }

    /// `thr_suspend`: until `thr_wake`, which may have come already, or `deadline`. One whose
    /// deadline is now only looks. `ETIMEDOUT`, and `interrupted`, which restarts only
    /// without a time, as stock.
    @inline(never) public borrowing func suspendThread(
        deadline: UInt64?, isZero: Bool, _ context: inout Sleepable
    ) throws(Failure) {
        let isWoken = locked(&context) { state, name, _ in
            name.withObject(&state) { thread, state in
                thread.share.withValue(&state) { share in
                    let was = share.isWoken
                    share.isWoken = false
                    return was
                }
            }
        }
        if isWoken { return }
        if isZero { throw .errno(.ETIMEDOUT) }
        do throws(WaitEnd) {
            let _: Bool = try process.object.state.wait(
                on: process.object.threadWakes, &context, reason: "lthr", deadline: deadline, endsFor: .signals
            ) { state, _ -> Bool? in
                let name = state.threadNumbered(id)!
                return name.withObject(&state) { thread, state in
                    thread.share.withValue(&state) { share -> Bool? in
                        if !share.isWoken { return nil }
                        share.isWoken = false
                        return true
                    }
                }
            }
        } catch {
            switch error {
            case .timedOut: throw .errno(.ETIMEDOUT)
            case .interrupted(let restart):
                if deadline != nil { throw .errno(.EINTR) }
                throw .interrupted(restart: restart)
            }
        }
    }

    /// `thr_wake`: also for the caller itself, whose next `thr_suspend` returns at once.
    /// `ESRCH`.
    public borrowing func wakeThread(_ number: Int, _ context: inout Sleepable) throws(Errno) {
        let isThere = process.object.state.withLock(&context) { state, spinning -> Bool in
            guard let wanted = Int32(exactly: number), let name = state.threadNumbered(wanted) else { return false }
            name.withObject(&state) { thread, state in thread.share.withValue(&state) { $0.isWoken = true } }
            process.object.threadWakes.wakeAll(&state, &spinning)
            return true
        }
        if !isThere { throw .ESRCH }
    }
}
