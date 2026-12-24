# 05 Execution

**Purpose.** Decide what runs where and when: threads on CPUs, and work on every other engine. Provide the contexts that the rest of the kernel runs in, and prove at compile time which one a piece of code is in.

## What it replaces

FreeBSD's execution core is the ULE scheduler, interrupt threads, `callout(9)`, `taskqueue(9)`, sleep queues and turnstiles, `epoch(9)`, and `cpuset(2)` with NUMA domains. It is a CPU scheduler. A GPU or an NPU is a device whose driver schedules it privately, and nothing weighs a CPU cluster against a GPU when heat is short.

We keep FreeBSD's scheduling *behaviour* where userland can see it, and widen the model below it.

## Engines

An engine is anything that computes. All engines share four properties, each an edge in the machine graph ([03](03-machine-graph.md)):

| Property | Meaning |
|---|---|
| Island | What powers it ([04](04-power.md)) |
| Performance domain | What sets its speed |
| Memory view | Which memory it reaches, and how ([06](06-memory.md)) |
| Thermal group | Whose heat budget it draws on |

They differ in queue discipline:

| Engine class | Who orders the work | The kernel's part |
|---|---|---|
| CPU | The kernel, thread by thread | Everything below |
| Firmware-scheduled (Mali CSF, recent NVIDIA) | Firmware on the device | Admission, priorities between contexts, time limits, fences |
| Kernel-scheduled (older GPUs, video codecs, NPUs) | The kernel, job by job | A job queue for each context, and fences |
| Opaque (a DSP running its own system) | The remote side | Message transport and power only |

The common vocabulary is what lets one policy report demand to power, and take a ceiling back, for all of them.

## CPU scheduling

### What is contract

- Priorities, scheduling classes and `rtprio(2)`, `nice`, and the POSIX scheduling calls.
- `cpuset(2)` and its hierarchy, affinity, and NUMA domain policies.
- What `ps`, `top` and `procstat` show: states, priorities, CPU numbers, run times, context-switch counts ([13](13-contract.md)).
- `kern.sched.*` names that programs or administrators read. Each is rendered, or listed as absent.
- Timing behaviour that programs rely on: an interactive thread stays responsive under load, and CPU shares for mixed `nice` values are close to stock's. Close is defined by measurement ([14](14-verification.md)).

### What is ours

- **CPU classes.** CPUs are grouped by capacity and by feature set. A machine with performance and efficiency cores, or with harts that differ (SpacemiT K3), has more than one class.
- **Placement by capacity and energy.** Each class publishes capacity (changed at once by a thermal ceiling) and an energy cost for each operating point. Placement uses both.
- **Feature-safe placement.** A thread that has used an extension runs only on CPUs that have it. The set of features that userland is told about is the intersection over the CPUs it may run on.
- **Run queues per CPU**, with FreeBSD's interactivity scoring as the starting policy, so that behaviour begins close to ULE's.

The scheduler is a **lib** module, generic over a "world" protocol (the clock, the CPU set, the switch primitive). The kernel supplies the real world. The model checker supplies another and runs every interleaving of small cases ([14](14-verification.md)).

## Contexts, as types

FreeBSD has rules about what may happen where: no sleeping in an interrupt filter, no sleeping in an epoch section, no sleepable lock under a spin lock. WITNESS and assertions catch violations at run time, on the paths that tests happen to reach. Here each context is a token, a zero-sized value that cannot be copied or forged ([01](01-types.md)):

| Token | Held by | Allows | Cannot produce |
|---|---|---|---|
| `Sleepable` | A thread holding no spin lock and in no epoch section | Blocking locks, allocation that waits, power-up | — |
| `InEpoch` | Code inside an epoch section | Reading epoch-protected structures | `Sleepable` |
| `InInterrupt` | A primary interrupt handler | Acknowledging the device, waking a thread | `Sleepable` |
| `Pinned` | Code that must stay on its CPU, with interrupts on | Per-CPU data; waiting for other CPUs | `Sleepable` |
| `Masked` | Code that has masked interrupts for a moment | Per-CPU data, further spin locks | `Sleepable` |
| `FenceSignal` | Code between publishing a fence and finishing it | Completing the fence; allocation from pools reserved beforehand | `Sleepable` |
| `Spinning` | Code inside a spin lock, which makes it | Further spin locks | `Sleepable` |

A function that may sleep takes `inout Sleepable`, and a lock takes the context `inout` too. While the lock's closure runs, the lock holds the caller's context exclusively, so using it inside does not compile. Passed `borrowing`, it could be captured and used there. A `deinit` has no context, so nothing that ends by itself can sleep. An interrupt handler is never given one, so calling such a function from a handler does not compile. The run-time checker stays, for what types cannot express: lock order between objects.

### Lock order

One table, in [`threads`](../lld/threads.md#lock-order). Each lock carries a rank, a debug build checks the order on every acquire, and a change that adds a lock adds its row.

## Interrupts

- A device interrupt has a **primary handler** that runs with `InInterrupt`, and optionally a **thread** that runs with `Sleepable`. This is FreeBSD's filter and interrupt-thread split, kept because drivers ported from FreeBSD are written to it.
- Routing, affinity and MSI allocation come from the machine graph and L1.
- A handler is registered through a [lease](07-lifetimes.md). Ending the lease masks the line and waits for running handlers, in one place.
- `vmstat -i` and the `hw.intr*` nodes are rendered from the same counters.

## Deferred work and time

| FreeBSD | Here |
|---|---|
| `callout(9)` | One heap of timers for each CPU. A timer is owned (`~Copyable`), and must be stopped before the object that has it ends. Stopping waits until it is not running, so it needs `inout Sleepable`. Dropping an armed one is a panic, never a timer that fires into freed state ([`threads`](../lld/threads.md#time)) |
| `taskqueue(9)` | Work queues. A work item belongs to a lease, and ending the lease drains it |
| `kthread`, `kproc` | Kernel threads, joined through an owned handle |
| Sleep queues, `msleep`, `cv_wait` | Wait queues with a typed reason, which is what `ps` and `procstat` show as the wait message |
| Timecounters, `clock_gettime` | A clock source chosen from the graph, published to the shared page for the fast path ([13](13-contract.md)) |

An idle CPU arms no timer it does not need.

## Reclamation without locks

The network stack and the name cache read shared structures without locking, and free them after a grace period. FreeBSD has `epoch(9)` and SMR for this. We provide one mechanism with their semantics. The `InEpoch` token is the proof that a reference read inside a section is not used outside it: such a reference is `~Escapable`, tied to the token.

## Fences

A fence is a point in an engine's timeline: "this job has finished". It has three states (pending, signalled, failed), and it is how work on different engines is ordered without copying: the display waits on the GPU's fence, the GPU on the video decoder's ([09](09-accelerators.md)). A fence is also something a thread can sleep on and a `kqueue` can watch.

The right to finish a fence is an owned value. Completing or failing consumes it, and dropping it fails the fence, so a fence finishes exactly once and never leaves a waiter behind ([09](09-accelerators.md)).

A submission that uses several buffers must lock all of them, and two submissions may name them in different orders. For that there is one lock type in which the younger contender backs off, releases what it holds and retries. The lock-order checker knows it.

## Open questions

- How close to ULE must CPU shares be? Proposed: within stock's own spread from run to run, measured.
- The AI harts of the SpacemiT K3: left off as stock does, or made a second CPU class from the start?
- Real-time: FreeBSD's guarantees are weak. Do we promise only what stock does?
- Whether work queues and interrupt threads should become one mechanism.
