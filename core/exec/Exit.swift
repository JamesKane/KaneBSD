// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Synchronization

// Ending a thread, joining it, and the reaper (docs/lld/threads.md, Ending a thread).

/// Who waits for a thread's `run` to return.
struct Joining: Waitable, ~Copyable {
    var isDone = false
    let waiters = WaitList()
}

/// Threads that have ended, linked through `waitNext`, and the reaper's wait for them.
struct Graveyard: Waitable, ~Copyable {
    var first: UInt64 = 0
    let waiters = WaitList()
}

/// For threads that only let time pass: nobody wakes this list.
struct Sleepers: Waitable, ~Copyable {
    let waiters = WaitList()
}

let graveyard = Late<SpinLock<Graveyard>>()
let sleepers = Late<SpinLock<Sleepers>>()
private let reaped = Atomic<UInt64>(0)
private let buried = Atomic<UInt64>(0)

/// Sleeps until the counter has reached `deadline`.
public func sleepThread(until deadline: UInt64, _ context: inout Sleepable) {
    do throws(Errno) {
        let _: Bool = try sleepers.value.wait(&context, reason: "pause", deadline: deadline) { _, _ in nil }
    } catch {
        // ETIMEDOUT, which is the point.
    }
}

/// How many threads the reaper has finished with.
// Acquiring: pairs with the reaper, so what it gave back is seen.
public func reapedThreads() -> UInt64 { reaped.load(ordering: .acquiring) }

/// How many threads have been handed to the reaper. It has finished with all of them when
/// `reapedThreads` is as large.
public func endedThreads() -> UInt64 { buried.load(ordering: .relaxed) }

/// The thread's stack is no longer in use: the reaper gets it.
func bury<C: Context & ~Copyable>(_ thread: ThreadRef, _ context: inout C) {
    let world = KernelWorld()
    graveyard.value.withLock(&context) { graveyard, spinning in
        // It is on no wait list, so the link is free.
        world[thread].waitNext.store(graveyard.first)
        graveyard.first = thread.rawValue
        buried.wrappingAdd(1, ordering: .relaxed)
        graveyard.waiters.wakeOne(&spinning)
    }
}

/// The end of every thread, once its `run` has returned.
// The context is consumed, since nothing comes after the end of the thread.
func exitThread(_ thread: borrowing Thread, _ context: consuming Sleepable) -> Never {
    thread.joining.withLock(&context) { joining, spinning in
        joining.isDone = true
        joining.waiters.wakeAll(&spinning)
    }
    withInterruptsMasked { masked in
        let exec = Exec(KernelWorld())
        exec.world[exec.world.currentThread()].state.store(ThreadState.dead.rawValue, .relaxed)
        // In no queue, on no list and in no heap, so nothing brings it back.
        exec.reschedule(.exit, &masked)
    }
    panic("a thread that had ended ran again")
}

/// The body of the thread that gives back what ended threads leave.
func reap(_: UInt, _ context: inout Sleepable) {
    let world = KernelWorld()
    while true {
        var dead: UInt64 = 0
        do throws(Errno) {
            dead = try graveyard.value.wait(&context, reason: "reaping", deadline: nil) { graveyard, _ in
                if graveyard.first == 0 { return nil }
                let all = graveyard.first
                graveyard.first = 0
                return all
            }
        } catch {
            panic("a wait without a deadline timed out")
        }
        while dead != 0 {
            let thread = ThreadRef(dead)
            dead = world[thread].waitNext.load()
            releaseThread(thread, &context)
            // Releasing: whoever sees the count sees what was given back.
            reaped.wrappingAdd(1, ordering: .releasing)
        }
    }
}

/// Takes the thread off the list, ends its stack, and drops the references of the running
/// thread and of the list. No lock is held around those. Also for a thread that never ran.
func releaseThread(_ thread: ThreadRef, _ context: inout Sleepable) {
    unlist(thread, &context)
    let address = UInt(thread.rawValue)
    // Sound: the list's reference, and the running thread's, are still counted here.
    let top = unsafe UnsafePointer<Thread>(bitPattern: address)!.pointee.stackTop.exchange(0, ordering: .relaxed)
    unsafe setThreadStack(top: top, isInUse: false)
    // Sound: `spawn` leaked the stack, and `stackTop` gave it out once.
    let stack = unsafe Stack(adopting: Address(top))
    stack.end(&context)
    // Sound: the reference that the running thread had, which was leaked when it was made.
    _ = unsafe Ref<Thread>(adopting: address)
    // Sound: and the list's.
    _ = unsafe Ref<Thread>(adopting: address)
}
