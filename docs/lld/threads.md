# LLD: `threads`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Built, with its models. It runs on all CPUs that start; QEMU gives it 4.* M1. High-level design: [05 Execution](../design/05-execution.md). It builds on [`kernel-layout`](kernel-layout.md) and [`kernel-memory`](kernel-memory.md).

**Purpose.** Run threads on every CPU: switch between them, put them to sleep and wake them, lend priority, end them, and start the CPUs. Give the rest of the kernel locks that sleep, timers, and the first lock-order table.

## The hard races, and what decides them

| Race | FreeBSD | Here |
|---|---|---|
| A thread is woken, and picked by another CPU, while its old CPU is still on its stack | The thread's lock is a pointer that moves from queue to queue, and points to a "blocked" lock meanwhile | **`onCpu`**, one atomic in the thread. While it is set, only that CPU may pick the thread |
| Two events wake one sleeper at once: a wake-up and a timeout | Flags in the thread, under two locks | **`wait`**, one atomic. Whoever changes it from *waiting* has woken the thread. Everyone else has not |
| A thread's priority is changed while it moves between queues | The thread's lock | **`queuedOn`**, one atomic, written only under that queue's lock |

A thread has no lock of its own.

## What the experiment showed

Run on 2026-12-24 with Swift 6.4.4 and the kernel's flags, on three ISAs.

| Question | Answer |
|---|---|
| Can a thread's or a timer's code be named by a type, so that no closure is stored? | Yes. The object it works on is typed too, and an object can hold a timer whose type names that object |
| Can the racing fields be generic over the world they run in, so that the checker runs the same code? | Yes, and it costs nothing: an exchange is still one instruction |
| Can a section with interrupts masked lend a token to a spin lock? | Yes |

## The thread

```swift
// [kernel] sketch
public struct Thread: ~Copyable, Counted {
    public let id: Int32                    // as stock's: above 100000
    public let name: ThreadName             // 20 bytes, as stock's
    let stackTop: Atomic<UInt64>            // the saved stack pointer is in the stack's own top word
    let core: ThreadCore<KernelWorld>
}
struct ThreadCore<W: ExecWorld>: ~Copyable {
    let state: W.Word                       // for whoever looks: ready, running, waiting, dead
    let onCpu: W.Word                       // the CPU whose registers hold it, or none
    let queuedOn: W.Word                    // the CPU in whose run queue it is, or none
    let wait: W.Word                        // none, waiting, woken, timedOut
    let basePriority, priority: W.Word      // stock's numbers: 0 to 255, lower is sooner
    let pinCount: W.Word                    // only the thread itself writes it
    // two pairs of links: one for a run queue, one for a wait list. Others for lending and the list of all threads
    // its own timer, for waiting; the CPU it is bound to, or any
}
```

- **Every field that changes is an `Atomic`**, most of them used with relaxed ordering, which is a plain load or store. A plain field changed through a shared reference loses its write ([`foundation`](foundation.md#what-the-experiment-showed)). The assembly's one word is outside Swift's sight, in the stack.
- A thread is a `Ref<Thread>`. One reference belongs to the running thread, one to its handle, and one to the list of all threads, which the debugger and the dump walk.
- A thread that timed out is on a wait list and in a run queue at once, until it runs. So each has links of its own.

```swift
public protocol ThreadBody {
    associatedtype Object: Counted & ~Copyable
    static func run(_ object: consuming Ref<Object>, _ context: inout Sleepable)
}
public func spawn<B: ThreadBody>(_: B.Type, _ object: consuming Ref<B.Object>, _ name: ThreadName, priority: UInt8,
                                 on: Binding = .any, _ context: inout Sleepable) throws(Errno) -> ThreadHandle
public struct ThreadHandle: ~Copyable {
    public consuming func join(_ context: inout Sleepable)      // `run` has returned
    deinit                                  // the thread goes on alone
}
```

- `thread_start` makes the thread's one `Sleepable`, and lends it to `run`. `Binding` is any CPU, or one.
- **CPU 0's boot code becomes a thread** as soon as there are zones ([order](kernel-layout.md#the-order-of-the-boot)), on the boot stack, with the `Sleepable` that `kernel_main` made. It never ends, so nobody gives back that stack.

| State | Set by | When |
|---|---|---|
| Ready | Whoever inserts it into a run queue | Under that queue's lock |
| Running | The CPU that picks it | The same |
| Waiting | The thread itself | Before it joins a list |
| Dead | The thread itself | With interrupts masked, just before its last switch |

Nothing decides by `state`. It is for `ps` and the debugger.

## Switching

`reschedule(_ why: .preempted | .yield | .block | .exit)` runs with interrupts masked and no spin lock held:

1. Take this CPU's run-queue lock.
2. **Only for `.preempted` and `.yield`**: put the current thread into this queue, preempted ones first among equals. Its `onCpu` stays set.
3. Take the best thread out. With none, the idle thread. Set its `onCpu`, and note its priority as what **runs here**. Release the lock.
4. If it is the same thread, return.
5. `setCurrentThread`, then `context_switch`.
6. On the new stack, `finishSwitch(left)`: store "none" in the left thread's `onCpu`, **releasing**. If it was for an exit, hand the thread to the reaper. Then, if this queue is not empty and another CPU is idle, interrupt that one.

| Rule | Why |
|---|---|
| A thread with `onCpu` set is only ever put into the queue of that CPU | That CPU cannot pick it before step 6, since its interrupts are masked. Or it picks it in step 3, and nothing needs to be switched |
| A CPU that takes work from another's queue skips threads with `onCpu` set, read **acquiring** | What step 6 released is the thread's saved stack pointer and stack |
| Nobody ever spins on `onCpu` | So it cannot be part of a deadlock |
| Whoever compares with "what runs there" uses the note from step 3, under the queue's lock | Between steps 3 and 6 the CPU's current thread is still the old one |

- **The last look in step 6** is at the queue and not at the thread, which may be gone by then. The store of `onCpu` and the load of the queue's count are sequentially consistent, and so are the waker's store of the count and its load of `onCpu`. So a thread that became free to move is noticed by one of the two.
- **On arm64 a full barrier follows each sequentially consistent store** (`fenceAfterOrderedStore`). The architecture does not ask for it: `stlr` and a later `ldar` stay in order. QEMU on an x86 host lets the load overtake the store, and threads missed their wake-ups. `testClosePosts` shows it.
- A thread that means to sleep always calls `reschedule(.block)`, even if it was woken meanwhile. It is then in this CPU's queue, and step 3 may pick it again.
- A new thread's stack is prepared so that its first switch arrives in `thread_start`, which calls `finishSwitch` like any other.

## Sleeping and waking

A wait list is plain data, inside the value that a spin lock guards. So the condition and the list are always under one lock, and a wake-up cannot fall between looking and sleeping.

```swift
// [kernel] sketch
struct Pipe: Waitable { var bytes: Ring; let waiters: WaitList }

let count = try pipe.wait(&context, reason: "piperd", deadline: nil) { pipe, spinning in
    pipe.bytes.isEmpty ? nil : pipe.bytes.take()        // nil: sleep, and look again after waking
}
pipe.withLock(&context) { pipe, spinning in
    pipe.bytes.append(…)
    pipe.waiters.wakeOne(&spinning)
}
```

**To sleep**, under the lock:

1. The closure returned nil. Set `wait` to *waiting*, and `state`.
2. Put the thread at the end of the list.
3. Arm the thread's own timer on this CPU, if there is a deadline.
4. Release the lock, but keep interrupts masked. `reschedule(.block)`.
5. Back again. **If there was a deadline and the thread was not timed out, take its timer out of the heap it was put into, if it is still there, under the lock of that CPU's timers. If it was timed out, take the object's lock and leave the list, if still on it.** Then set `wait` to *none* and ask the closure again. If it says nil and the time is over: `ETIMEDOUT`.

So once a wait has ended, no list and no heap has the thread. Nothing that comes late can find it, and nothing has to be waited for when it exits.

**To wake**, under the lock: take the thread with the best priority off the list, the oldest among equals. Compare-and-exchange its `wait` from *waiting* to *woken*. If that fails, a timeout was first: try the next. If it succeeds, `makeReady(thread)`.

**The thread's timer** goes off under the lock of its CPU's timers, which stays held: compare-and-exchange `wait` from *waiting* to *timed out*, and on success `makeReady`. It touches neither the list nor the object's lock.

**`makeReady`**: read `onCpu`, acquiring. If it is set, choose that CPU. Otherwise the CPU it is bound to, or the scheduler's choice. Under that queue's lock, insert the thread. If it should run before what runs there, interrupt that CPU, or set `needsReschedule` if it is this one.

- A thread cannot run, and so cannot end, between the exchange and `makeReady`. So the waker may touch it until then, and not after.
- The exchanges of `wait` are relaxed. What the waker wrote reaches the sleeper through the run queue's lock, and, if it asks again, through the object's.
- A list is not sorted, because a sleeper's priority may change. The best is looked for when waking, as in stock's sleep queues.
- Interrupt handlers may wake. They have no `Sleepable` and cannot sleep.
- The race is `Exec.wait`, over any lock and any world; `SpinLock.wait` is a shell around it. A deadline is a value of the counter.
- `reason` is what `ps` shows. It has at most 8 characters, as stock's.

## Changing a priority

Only under the *lending* lock, so only one CPU changes priorities at a time.

| `setPriority(thread, new)` | A CPU that inserts the thread, under its queue's lock |
|---|---|
| 1. Store `priority` | 1. Store `queuedOn` |
| 2. Load `queuedOn`. None: done | 2. Load `priority`, and insert by that. Note in the queue's own record under which it was inserted |
| 3. Take that queue's lock. If `queuedOn` is still the same and the note differs, move the thread. Compare it with what runs there | |
| 4. If `queuedOn` has changed, begin again at 2 | |

All four loads and stores are sequentially consistent: either the inserter sees the new priority, or the changer sees the queue. The changer moves the thread from list to list and leaves the queue's count alone: an idle CPU reads the count without the lock, and if it found 0 for a moment, it would wait beside a ready thread. A thread that lowers its own, as it releases a lock, also corrects "what runs here", and reschedules if the queue has a better one. For a thread that is running on another CPU, that note stays as it was. The cost is at most one switch too many.

## Preemption

- **When**: as an interrupt returns to code that had interrupts on, if `needsReschedule` is set and `pinCount` is 0. Also when `pinCount` falls to 0 with it set, and when anything turns interrupts on again with it set and `pinCount` 0: a spin lock's release, the end of `withInterruptsMasked`, and the console's lock.
- `needsReschedule` belongs to a CPU, and only that CPU writes it. Another sends an interrupt, whose handler sets it.
- Spin locks mask interrupts, so a thread that holds one is never preempted.
- `withPinned(&context) { pinned in … }` keeps the thread on its CPU and running, with interrupts on. It holds the caller's context, so the closure cannot sleep. `Spinning`, `InInterrupt` and `Masked` prove as much without it (`StaysPut`).
- **Random preemption**, a boot setting for tests: each time a spin lock's release turns interrupts on, and each interrupt, draws a number, and may do `reschedule(.yield)`. In this mode step 3 takes *any* ready thread at random, not the best. The seed is printed, and can be set. Tests of priority therefore check who holds which priority, and not who ran first.

## Locks that sleep

```swift
public struct SleepLock<Value: ~Copyable>: ~Copyable {
    public borrowing func withLock<R: ~Copyable, E: Error>(_ context: inout Sleepable,
        _ body: (inout Value, inout Sleepable) throws(E) -> R) throws(E) -> R
}
public struct SharedLock<Value: ~Copyable>: ~Copyable {
    public borrowing func withShared<R: ~Copyable, E: Error>(_ context: inout Sleepable,
        _ body: (borrowing Value, inout Sleepable) throws(E) -> R) throws(E) -> R
    public borrowing func withExclusive<R: ~Copyable, E: Error>(_ context: inout Sleepable,
        _ body: (inout Value, inout Sleepable) throws(E) -> R) throws(E) -> R
}
```

**`SleepLock` is one word**: the owner's address, and a bit for *contested*.

| | Uncontested | Contested |
|---|---|---|
| Take | Exchange 0 for myself, acquiring | Spin for a few microseconds while the bit is clear. Then, under the lending lock: set the bit, or take the lock if it is free by now; lend; sleep |
| Release | Exchange myself for 0, releasing | The exchange fails because of the bit. Under the lending lock: give the lock to the best waiter, and wake it |

Spinning has a fixed limit and never looks at the owner. That may be gone already: only the lending lock, with the bit set, keeps it.

**Priority lending.** One spin lock for the whole kernel, *lending*, guards all of it: which thread waits for which, and what each owner has been lent.

- A thread that must wait is put into the owner's list of **lenders**, with the address of the lock. The owner's priority becomes the best of its own and its lenders'.
- If the owner is itself waiting for a `SleepLock`, the same is done for that lock's owner, and so on. The chain cannot change meanwhile: a contested lock is only released under the lending lock, and nobody stops waiting for one early.
- **On release, all under the lending lock**: choose the best waiter; write it into the word, with the bit if others wait; move those others to its lenders and work out its priority; work out the old owner's; and last, wake it.
- A chain that comes back to its start is a deadlock, and a panic that names every thread and lock in it.

One global lock is only taken when a sleep lock is contested. It keeps the proof small, and the interface does not show it. It is split if measurements ask for it.

The lock goes straight to the best waiter, so nobody starves. The price is that the lock is idle until that thread runs. Spinning first makes that rare. This too is measured, on the boards of M6, against stock's rule, where anyone may take a released lock.

**`SharedLock` is made of the parts above**: a `SleepLock`, the *gate*, a count of readers, and a place for one writer to wait.

- The count and the writer's wait list are in one spin lock. A reader takes the gate, counts itself, and gives the gate back. As it leaves it takes only the spin lock, and wakes the writer if it was the last. A writer takes the gate, waits with `wait` until the count is 0, and keeps the gate until it is done.
- So a waiting writer keeps new readers out, and all who wait lend to the writer. Nobody lends to readers, as with stock.

## Lock order

```swift
public enum LockRank: UInt8 { … }       // in foundation. SpinLock and SleepLock take one when they are made
```

| Rank | Lock |
|---|---|
| 10 | Address space of the dynamic region |
| 20 | Kernel page tables |
| 30 | Any object's own lock, also one with a wait list (default) |
| 40 | Zone |
| 46 | The magazines' zone |
| 50 | Frames |
| 60 | Lending |
| 70 | Timers of a CPU |
| 80 | Run queue of a CPU |
| 90 | List of all threads |
| 100 | Console |

- These are the spin locks. Locks that sleep have their own order, which is empty in M1, and all come before every spin lock.
- Two locks of one rank are never held together, except two run queues, the lower CPU number first, and two memory objects, the front first. Ranks are even: the check has one bit for each two.
- **Under a lock of rank 40 or more nothing is allocated, freed, or dropped as the last reference**, because that takes a zone's lock.
- Making a mapping takes rank 10, so it cannot be done under an object's lock.
- **A debug build checks each acquire**: the new rank must be above the highest held. Spin locks are noted for each CPU, sleep locks for each thread. The check is a call up from `foundation`, `lock_check`, next to the ones it has.

**For M2**, proposed by its four designs, and not built:

| Order | Locks that sleep, and what is waited for like one | Design |
|---|---|---|
| 1 | The offset of an open regular file (a flag, not a lock) | [`vnode-layer`](vnode-layer.md#open-files) |
| 2 | A range of a file | `vnode-layer` |
| — | *Program memory may be touched while 1 and 2 are held, and nothing below* | [`syscall-path`](syscall-path.md#memory-of-the-program) |
| 3 | The list of mounts | `vnode-layer` |
| 4 | A mount's write section. Under a vnode it is only tried | `vnode-layer` |
| 5 | A mount's renames | `vnode-layer` |
| 6 | Vnodes: a directory before what is in it. In `rename`, [the order of the tree](vnode-layer.md#along-a-path) | `vnode-layer` |
| 7 | A filesystem's own | |
| 8 | The map of an address space | [`address-spaces`](address-spaces.md#locks) |

| Rank | New spin lock | Design |
|---|---|---|
| 24 | The process tree | [`process-lifecycle`](process-lifecycle.md#lock-order) |
| 26 | A process. Never two at once | `process-lifecycle` |
| 28 | A mount's table of vnodes | `vnode-layer` |
| 32 | A memory object. Two only front, then back | `address-spaces` |
| 34 | Page tables of a space | `address-spaces` |
| 36 | Lists of a frame's mappings | `address-spaces` |
| 38 | The enders' lists | `address-spaces`, `vnode-layer` |

**Built** in `core/exec/Held.swift`: a `SleepLock` and a `SharedLock` take an `order` when they are made, and each thread has a list of what it holds of these kinds, at most 16, in every build. Waiting for one with something later held is a panic, also when nobody else wants the lock. Lending still finds a cycle, but only when it closes. Gates and ranges, which are no locks, note themselves with `willTake` and `hasReleased`. Two waits belong to the order too: at a mount's `crossings`, with nothing of 3 or later held, and in `ender.finish`, with nothing later than 3.

Ranks 10 and 20 come before these, so no kernel mapping is made under any of them.

## Ending a thread

1. `run` returns. The thread wakes whoever joins it.
2. With interrupts masked, it sets `state` to dead and calls `reschedule(.exit)`. It is in no queue, no list and no heap, so it never returns.
3. The next thread's `finishSwitch`, which holds no lock, puts it on the reaper's list and wakes the reaper.
4. The reaper, a thread, takes it off the list of all threads, exchanges `stackTop` for 0 and ends the stack of that name, and drops two references: the running thread's and the list's.

The stack is in use until step 3. Joining does not mean that the stack is gone, only that `run` has returned.

## The scheduler

A plain policy behind an interface. It is **lib** code, and knows a thread only as far as this:

```swift
public protocol Schedulable {                   // a handle to a thread
    var priority: UInt8 { get }
    var mayMove: Bool { get }                   // `onCpu` is none, read acquiring, and it is not bound to a CPU
    // its run-queue links
}
public protocol SchedulerPolicy: ~Copyable {
    associatedtype Item: Schedulable
    mutating func insert(_ item: Item, priority: UInt8, first: Bool)
    mutating func takeBest() -> Item?
    mutating func takeForOther() -> Item?               // only one that may move
    mutating func remove(_ item: Item, priority: UInt8)
    mutating func move(_ item: Item, from old: UInt8, to new: UInt8)  // never seen without it
    func shouldPreempt(running: UInt8, by new: UInt8) -> Bool
    func slice(running: UInt8) -> Duration?             // nil: nobody waits for this CPU at that priority
}
```

- M1's policy: 64 lists by priority with a bitmap, first come first served within one, 100 ms of time each, as stock's round-robin default.
- **A preempted thread keeps what is left of its time**, and gets it back when it is picked again; if none is left, it goes to the end of its list. With a whole slice at each pick, a better thread that wakes often would keep the others of that priority waiting for ever. A thread that sleeps or yields begins with a whole one.
- Two priorities in the same list, so within four, count as equal: neither preempts the other.
- **The slice** is a time in the run queue, under its lock, set in step 3 of a switch, and when an equal thread is inserted. The hardware is set to the earlier of it and the first timer, **after the queue's lock is released**, since timers come before run queues. For another CPU, that is a `.timers` interrupt. At the slice's end the CPU does `reschedule(.yield)`.
- **Placement**: the last CPU if it is idle, else an idle one, else the last. If a thread goes into a busy CPU's queue and may move, one idle CPU is interrupted, to come and take it.
- **An idle CPU**, with interrupts masked, looks at its own queue, then once at the others', and then waits for an interrupt. So a wake-up in between is not lost: `sti; hlt` on amd64, and `wfi` with interrupts masked elsewhere. The idle thread never sleeps and does no other work.
- Interactivity, CPU classes and sharing of the load come in M6, behind the same interface.

## Time

```swift
public struct Instant: Comparable { let nanoseconds: UInt64 }       // since boot
public func now() -> Instant

public protocol TimerBody {
    associatedtype Object: Counted & ~Copyable
    static func fire(_ object: borrowing Object, _ context: inout InInterrupt)
}
public struct Timer<Body: TimerBody>: ~Copyable {       // a field of the object
    public init() throws(Errno)                         // its node is memory of its own, so the value may move
    public borrowing func arm(at: Instant, for: borrowing Ref<Body.Object>, _ context: inout some Context & ~Copyable)
    public borrowing func armAgain(at: Instant, _ context: inout some Context & ~Copyable)     // from `fire`, which has no Ref
    public borrowing func stop(_ context: inout Sleepable)      // when it returns, `fire` is not running
    deinit                                              // armed or firing: a panic
}
```

- Each CPU has its armed timers in a pairing heap through the nodes' own links: no allocation, and exact deadlines. The hardware is set for the first one only. An idle CPU with no timer gets no interrupt.
- **`arm` panics if the timer is not a field of the object it is given**, by its address. Otherwise safe code could arm it for an object that ends first.
- `Duration` is ours, in nanoseconds: Swift's divides 128-bit numbers. Deadlines are rounded up to a value of the counter, so nothing is early.
- A deadline that has passed is moved to the next tick, so a `fire` that always arms for *now* cannot keep a CPU in its interrupt.
- **A timer has a home**: the CPU it was made on. That CPU's lock guards its node, always. Arming it from elsewhere may need an interrupt to that CPU, to set its hardware.
- A sleeping thread's timer is not one of these. It is armed and removed only by the thread itself, on the CPU where it goes to sleep.

| Node is | `arm` | The deadline comes | `stop` |
|---|---|---|---|
| Idle | Into the heap: armed | — | Nothing |
| Armed | Moves in the heap | Out of the heap: firing. The lock is released, and `fire` called | Out of the heap: idle |
| Firing | Firing, *and armed again* | As soon as `fire` has returned: idle, or armed if it was armed again | Marks it as stopping, which refuses `arm`, and spins until `fire` has returned: idle |

- `stop` may spin because its caller holds no spin lock, and `fire` runs to its end with interrupts masked, on another CPU. On its own CPU `fire` has always ended already.
- **A `Timer` must be stopped before its object ends.** [05](../design/05-execution.md) says that dropping one cancels it and waits, but a `deinit` has no context and may not wait. 05 is corrected.

## Between CPUs

```swift
public enum InterCpu: UInt8 { case reschedule, shootDown, timers, stop }
public func interrupt(_ cpus: CpuSet, _ kind: InterCpu)
```

- `CpuSet` and `CpuTable` are L1's, and are filled here. **The boot CPU is 0**, and the others are numbered in the machine graph's order.
- A kind that is sent twice before it is handled is handled once, so each handler looks at shared state and does not count.
- Two sets are kept here: CPUs that are **on**, which take part in shoot-downs, and those that **schedule**, which may be given threads. A CPU joins the second as it first becomes idle.

**Starting CPUs**, one after another, by CPU 0:

1. Make its area, its emergency stacks, its zone caches and its idle thread.
2. Fill in the start block, last the hardware id that is expected, and call L1's `startCpu`.
3. The CPU claims the block and arrives in `secondary_main` ([`kernel-layout`](kernel-layout.md#starting-a-cpu)).
4. Interrupt controller and timer. Then it joins the CPUs that are on, by `kernel-memory`'s steps, and becomes its idle thread.
5. CPU 0 waits up to a second for the claim, with interrupts on and not pinned, so that it answers shoot-downs. Then it exchanges the id for *none*. A CPU that did not come is named, and left off. Its memory is leaked, and the next CPU gets a number and an area of its own.

**Stopping them** for a panic or the debugger: `stop` goes to every CPU that has arrived. It is an NMI on amd64, and an interrupt elsewhere. Each notes its frame in `stoppedFrame`, sets a bit, and waits for one word to say *go on*. After a panic nothing says so. After the debugger, each drops everything it has cached and returns. The one that stops them waits a second for the bits, and names who is missing.

If two CPUs panic at once, one atomic holds the number of the first. The second sets its bit and waits, as if it had been stopped.

**What an interrupt does** is in one shared file, `Interrupts.swift`. `machine-graph`'s `Platform` calls these, and nothing else of `threads`:

```swift
func timerInterrupt(_ context: inout InInterrupt)       // timers that are due, then the slice
func interCpuInterrupt(_ kinds: InterCpuSet, _ context: inout InInterrupt)      // reschedule, timers; shootDown goes to kernel-memory
func stopHere(_ frame: inout TrapFrame)                 // from an NMI too, so no token
```

And `threads` calls these of `Platform`: `now()`, `setTimer(at:)`, `send(_:to:)`, `sendStop(to:)`, `startCpu(_:)`, and the graph's list of CPUs.

## What this adds elsewhere

Written and tested first, by one hand:

| Module | What |
|---|---|
| `foundation`: contexts | `Masked`, `Pinned`, `StaysPut`; `withInterruptsMasked`. `Spinning.init` becomes `@unsafe public`, for the checker's lock |
| `foundation`: locks | `LockRank`, and a rank for `SpinLock`; `withLock(…, thenMasked:)`, which releases and keeps interrupts masked for one more closure; `Late.isStarted` |
| `foundation`: memory | `Table`; `memory_free` with an alignment |
| `foundation`: calls up | `lock_check`; `interrupts_on_again`; `panic_begins`, which says whether this CPU is the first, and does not return on a second; `panic_reported`, which stops the CPUs, enters the debugger and writes the dump. They replace `enterPanic`'s count and `afterPanicReport` |
| `arch` | `CpuTable`, `stoppedFrame`, `console_moved`. `TrapHandlers.beforeReturn` is the preemption check. The saved stack pointer is the stack's top word |

## Failures

| Failure | Result |
|---|---|
| No memory for a thread | `spawn` throws `ENOMEM` |
| Sleeping in a `Pinned` or `Spinning` closure, or a handler | Does not compile |
| Ending a thread that holds a sleep lock | Cannot happen: the lock ends with its closure |
| Rank broken, chain of waiting closed, armed timer dropped, thread in two queues | Panic, with the threads and locks |
| A CPU does not start | A message, and it stays off |

## Tests

| Where | What |
|---|---|
| Host | The policy against a simple model; the timer heap; the lending rules on random graphs of threads and locks |
| Checker | The models below |
| Kernel, 4 CPUs, three ISAs | Threads that wake each other in a ring; producers and consumers with deadlines that nearly expire; a lock that all fight for, with the count checked; a low, a middle and a high thread that show lending, with the low one running, queued and waiting; 10,000 threads made and joined; timers that fire in order and never early, and are stopped while firing. All of it again with random preemption, and with failing allocations |

**The models run the kernel's code**, generic over a world that the kernel and the checker each supply. The part that both this and [`kernel-memory`](kernel-memory.md#tests) need is one protocol:

```swift
public protocol World {                         // core/exec/World.swift has it in full
    associatedtype Word: ~Copyable              // atomic: load, store, exchange, compareExchange, add, or, with orderings
    associatedtype Plain: ~Copyable             // guarded by a lock or by masking: load, store
    associatedtype Lock: ~Copyable              // has a rank, and guards the Plain words that its comment names
    func makeWord(…), makePlain(…), makeLock(…) // the checker must know each location, so the world makes them
    func withLock<C: Context & ~Copyable, R>(_ lock: borrowing Lock, _ context: inout C, _ body: (inout Spinning) -> R) -> R
    func masked<R>(_ body: (inout Masked) -> R) -> R
    func pinned<C: Context & ~Copyable, R>(_ context: inout C, _ body: (inout Pinned) -> R) -> R
    func cpu(_ context: inout some StaysPut & ~Copyable) -> Int
    func cpuHint() -> Int                       // may be out of date
    func wait(_ word: borrowing Word, until: (UInt64) -> Bool)      // acquiring. Every loop that only waits
    func fence()
    func interrupt(_ cpu: Int, _ kind: InterCpu)
}
public protocol ExecWorld: World {
    subscript(thread: ThreadRef) -> ThreadCore<Self> { borrow }     // a ThreadRef is an address, or a number
    subscript(timer: TimerRef) -> TimerNode<Self> { borrow }
    subscript(cpu cpu: Int) -> CpuExec<Self> { borrow }             // its run queue, timers and idle thread
    func currentThread() -> ThreadRef
    func switchTo(_ next: ThreadRef, _: inout Masked) -> ThreadRef  // returns the thread that was left
    func now() -> UInt64
    func setTimer(at: UInt64?)
    func idleWait(_: inout Masked)              // turns interrupts on and waits, as one step
    func exited(_ thread: ThreadRef, _: inout Masked)               // its stack is no longer in use
}                                               // and a withLock(…, thenMasked:), and random() for preemption
public struct Exec<W: ExecWorld> { let world: W }                   // every operation is an extension of this
```

- A thread's timer is the first field of its `ThreadCore`, and that is the first of `Thread`. So `TimerRef(of: thread)` is the thread's address with its lowest bit set, and whoever takes a timer from the heap can tell whose it is.
- Swift hands out a `borrow` through a protocol only for a type that must have an address, so the words of every world contain an `Atomic`.

- In the kernel, `Plain` is an `Atomic` used relaxed, so it is a plain load or store, without `unsafe`. In the checker it is a plain variable, and using it without its lock is a race that is found.
- `Lock` is a `SpinLock` that holds nothing. Its tokens and ranks are the same as everywhere.
- `switchTo` saves one thread's registers and reads the other's. The checker treats these as plain accesses, so an `onCpu` that is stored without releasing is found, as a data race at the switch.

**The checker has three things for this**, beside its atomics and plain variables:

| New | Meaning |
|---|---|
| Threads apart from CPUs | `switchTo` stops one thread and goes on with another on this CPU. The thread that goes on sees what *this CPU* has seen, not what it saw elsewhere. Going on with a thread that still runs on another CPU is a failure |
| Preemption | After a handler returns, a hook runs in the interrupted thread, which may switch |
| `idleWait` | Turning interrupts on and waiting is one step. A model can also do it in two, to plant the bug |

| Model | Cases | Planted bugs |
|---|---|---|
| Sleep and wake | One sleeper, a waker and a timeout; two sleepers and one wake-up; a sleeper that sleeps again | The condition checked before the lock; the lock released before joining the list; both the timer and the waker calling `makeReady`; a timed-out thread that stays on the list; a woken one whose timer stays armed |
| Switch | A thread woken while it switches away; a third CPU looking for work; the same with that CPU idle | The last look in step 6 left out; `onCpu` cleared before the switch; cleared without releasing; not looked at when taking work; ignored by `makeReady`; a blocked thread inserted by step 2 |
| Priority | A change against an insert, against a pick, and against an idle CPU that looks for work | The change made by `remove` and `insert`; `queuedOn` loaded without sequential consistency; not looked at again under the lock |
| Shared lock | Two readers and a writer | The count looked at outside the spin lock |
| Sleep lock | Three threads and two locks | The bit set without the lending lock; the other waiters not moved; the old owner's not worked out again |
| Timer | Arming, firing and stopping on two CPUs; arming again from `fire` | `stop` that does not wait; `arm` accepted while stopping |
| Exit | A thread that ends while it is joined, after a wait with a deadline | The stack given back before `finishSwitch` |
| Idle | A wake-up as a CPU goes idle | Interrupts turned on before waiting; its own queue not looked at |

Each model also checks, at every step, that no thread is in two run queues or runs on two CPUs, and that a queued thread is in the list of its priority.

## Jobs

| Job | Files in `core/exec/` | Needs |
|---|---|---|
| Shared, before the others: **done** | `World`, `ThreadCore`, `TimerHeap`, `Exec`, `InterCpu`; the kernel's world, in `Thread` | |
| Checker: **done** | The three things above, in `check/Check/`, each with small models of its own | |
| Threads and scheduler: **done** | `Thread`, `Switch`, `RunQueue`, `WaitList`, `Exit`, `Pinned`; the preemption check; the boot thread | |
| Locks: **done** | `Lending`, `SleepLock`, `SharedLock` | Its kernel tests need threads |
| Timers: **done** | `Timer`, `Clock` | |
| CPUs | `StartCpus` | Threads |
| Models | `check/Models/`, by someone who wrote none of the above | The code of each |

Switching, waking, the run queue and priorities are one job, since each race is between two of them.

**What the jobs ask of each other.** All are in extensions of `Exec<W>`, and no others are called across jobs:

| Function | Written by | Called by | Meaning |
|---|---|---|---|
| `makeReady(_ thread, _: inout Spinning)` | Threads | Locks, timers | [Sleeping and waking](#sleeping-and-waking) |
| `reschedule(_ why, _: inout Masked)` | Threads | Locks | [Switching](#switching) |
| `setPriority(_ thread, to: UInt64, _: inout Spinning)` | Threads | Locks | Under the lending lock. Corrects "what runs here" if the thread is the current one, and sets `needsReschedule` |
| `timeOut(_ thread, _: inout Spinning)` | Threads | Timers | A thread's own timer went off. Under the lock of that CPU's timers |
| `endSlice(now: UInt64, _: inout InInterrupt)` | Threads | Timers | Sets `needsReschedule` if the running thread's time is over |
| `armOwnTimer(at: UInt64, _: inout Spinning)` | Timers | Threads | Of the current thread, on this CPU, under the object's lock |
| `removeOwnTimer(_: inout some Context)` | Timers | Threads | Of the current thread, from whichever CPU's heap has it, if one still has |
| `setHardwareTimer(_: inout some StaysPut)` | Timers | Threads | To the earlier of the first timer and the slice's end. No run queue's or timers' lock is held |

Times are values of the counter. The policy's lists are `Plain` words of the world, so its functions take the world and are not `mutating`; otherwise its interface is the one above.

## An open question

Two idle CPUs may take one thread from each other for ever: each finds it in the other's queue before that one runs it. It needs both to be idle again in time, over and over, and no test has shown it. If a model or a measurement does, the rule will be that a CPU does not give away the thread it was just interrupted for.

## Left out

- Processes and program threads: M2. It will also need waits that a signal interrupts, a wait for a condition under a `SleepLock`, and a notice when a thread has left its CPU. The first changes how `wait` and `onCpu` are stored, sequentially consistent, and how `wait` is exchanged: its word has a mask beside the state ([`syscall-path`](syscall-path.md#waiting-signals-and-restarts)). A sleep lock that is only tried, and a way to end the current thread from anywhere, are new.
- One thread on several lists, for `poll`: M4. Interrupt threads, work queues and leases: M3. Epochs: M5. CPU classes, and taking a CPU away: M6.
- A wait for a sleep lock that can be given up. The proof of lending rests on there being none.

## What the owner decided

1. **A released sleep lock goes to the best waiter**, not to whoever comes first. It is fairer than stock, and easier to prove. It may cost throughput under heavy contention, which is measured in M6, on the first boards. *Recommended.*
2. **Priority lending under one global lock** until measurements say otherwise. *Recommended.*

## What the first review changed

Fable found seven errors and thirteen gaps. The largest: a thread that timed out was in two queues with one pair of links; a late timer could end the thread's *next* wait, or find a thread that was gone; nothing said how the priority of another CPU's thread is changed; a preempted sleeper could be queued twice.

The sequence number in `wait` is gone. It was there so that late timers could be ignored, and now there are none. `SharedLock` is made of a `SleepLock`, so lending has one case instead of two.

The review of all four together found no cycle among the waits, and one path that broke the lock order: setting the hardware for a slice. It also showed that the checker could not run these models yet.
