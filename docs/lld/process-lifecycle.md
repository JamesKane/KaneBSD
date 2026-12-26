# LLD: `process-lifecycle`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. The shared types are built.* M2. High-level design: [10 Processes and security](../design/10-process-security.md). It builds on [`threads`](threads.md). Its sisters are [`syscall-path`](syscall-path.md), [`address-spaces`](address-spaces.md) and [`vnode-layer`](vnode-layer.md).

**Purpose.** Make processes, replace what they run, end them, and let others wait for them. For each piece of a process: who owns it, who frees it, and when. With room for debuggers and process descriptors, which come in M4.

## The hard races, and what decides them

| Race | FreeBSD | Here |
|---|---|---|
| Two waiters for one zombie, or a waiter and a debugger | `proctree_lock`, and bits that say which references are left | **The tree's lock.** Who takes the zombie out of the tree under it has it |
| A parent that exits while its child exits | `proctree_lock` | The same lock, held for both changes as a whole |
| A signal to a group while a member forks | A sleep lock for each group, tried and tried again | The child **joins the group under the tree's lock**, after a look for signals. The sender walks the group under the same lock |
| A thread that must end, and sleeps | Flags, and a walk that unsuspends or aborts sleeps | `attention` and the exchange of `wait` ([`syscall-path`](syscall-path.md#waiting-signals-and-restarts)) |
| Two threads that call `execve` or `_exit` at once | `p_singlethread` | One field, *gatherer*, under the process's lock. The second one goes to the boundary, and one that wants to exit tries again |
| `execve` fails after the old memory is gone | The process is killed | The new memory is made beside the old one |

## The parts

```swift
// [kernel] sketch, services/process
public struct Process: ~Copyable, Counted {
    let id: Int32
    let stage: Atomic<UInt64>               // changed with both locks held, so either is enough to read it
    let state: SpinLock<ProcessState>       // rank `process`
    let links: TreeCell<ProcessLinks>       // guarded by the tree's lock
    let children: TreeWaitList              // who waits for something to happen to a child. The same lock
    let gathered, resumed, released: StateWaitList   // reached only with `inout ProcessState`: the gatherer; parked threads; a vfork's parent
    let childSignal: SignalRecord           // the one SIGCHLD about it. Guarded by the lock of the process that is its parent
}
struct ProcessState: ~Copyable {            // the process's own affairs
    var threads: ThreadList /* each with a mark: parked */; var gathering: Gathering?; var stopped: StopReason?
    var space: Use<AddressSpace>?           // nil from the exit on
    var files: Use<DescriptorTable>?; var directories: Use<Directories>?
    var isBorrowing: Bool                   // the memory is its parent's, who waits: `vfork`
    var credential: Ref<Credential>; var limits: Ref<Limits>?
    var signals: SignalState                // actions, pending
    var groupSignals: UInt64                // how many signals to its group it has been sent
    var image: Image                        // name, arguments, text vnode
}
struct ProcessLinks: ~Copyable {            // its place among others
    var parent, realParent: ProcessRef?; var firstChild, nextSibling: …
    var group: Ref<ProcessGroup>?           // which has a Ref<Session>. Left under the lock, when it is collected
    var reaper: ProcessRef; var debugger: ProcessRef?; var firstOrphan, nextOrphan: …
    var ended: Ended?                       // status and usage, from *zombie* on
    var claims: Claims                      // who may still collect it: parent, descriptor
}
public struct ProgramThread: ~Copyable, Counted {
    let process: Ref<Process>
    let signals: …                          // its mask and pending set, under the process's lock
}
```

- **One lock for the whole tree**, a spin lock of rank `processTree`. It guards the tables of ids, parents, children, groups, sessions, reapers, debuggers and zombies. Everything done under it is a few links. The walks (a signal to a group, reparenting all children) are as long as the group.
- The first plan in [10](../design/10-process-security.md) was a lock for each subtree. A process and its debugger, its reaper, its group and its parent can be in four subtrees. Every exit would lock several, in an order that changes as the tree does. Stock lives with one `proctree_lock` that sleeps. A spin lock held for a microsecond is already better. All access goes through one type, `ProcessTree`, so it can be split later.
- **What `TreeCell` does**: its value can be reached only with `inout ProcessTree`, which only the lock gives. So a field of a process that the tree's lock guards cannot be read without it. The wait lists too: `threads` allows one list inside a lock's value, and here there is one for each process. `wait` has a form that takes the list, `wait(on: process.children)`, and may return a value that cannot be copied. *Built*: both kinds of list are a `GuardedWaitList<Value>` of `core/exec`, which asks for the lock's value at each use. It does not see whether that is the value of the **right** process, so a `StateWaitList` is used with its own process's lock only.
- *Built*: `TreeCell` is `GuardedCell<Value, ProcessTree>` of `foundation`. Each lock's value has a key, and a cell knows the key of its lock. So it also does for many locks of one type: a thread's part and a signal's record are cells of `ProcessState`, and the wrong process's lock is a panic. A cell can be **passed on** to another lock by whoever holds the present one, which is how a `SIGCHLD` record follows its child to a new parent.
- `ProcessRef` is an address without a count, and can be used only with the tree's guard. Swift does not stop one from being kept too long. It has the process's *serial*, which no other process ever gets, and that is compared at each use, in every build. *Built*: `GuardedRef` of `foundation`.

| Stage | Means | In the tree | Threads | Has memory and files |
|---|---|---|---|---|
| *making* | Fork is at work. Only the thread that forks knows it | No | None | Some |
| *alive* | | Yes | 1 or more | Yes |
| *exiting* | One thread is left, taking it apart | Yes | 1 | Until they are ended |
| *zombie* | Only its status is left | Yes | The last one may still be leaving its CPU | No |
| *gone* | Collected. Its number is free, unless a group or session still has it | No | None | No |

A process is *stopped* or *traced* beside that, not instead of it. [10](../design/10-process-security.md)'s one enum is corrected: a process that a debugger holds can be told to exit.

## Who owns what

| | Owned by | Ended by | When |
|---|---|---|---|
| Address space | Processes, by `Use`: two during `vfork` | The last use | Exit, or `execve`'s commit |
| Descriptor table | Processes, by `Use`: several after `rfork` | The last use closes the files, with the caller's context | Exit |
| Kernel stack, thread | The running thread | `threads`' reaper thread | After its last switch |
| `Process` | Its threads, one `Ref` each, dropped **before the last switch**; the tree, one; whoever holds it for a moment | The last `Ref`: plain memory, so a `deinit` is enough | After *gone*, or later |
| Group, session | The members' `Ref`s keep the memory. **The id's mark goes when the last member leaves**, under the tree's lock, and the terminal's note of the group is cleared there too | | |
| Places under `maxproc` and `RLIMIT_NPROC` | The process, until it is collected: zombies count, as on stock | | |
| Process id | The table, by four marks: process, group, session, reaper subtree (stock's `p_reapsubtree`: the number of the reaper's child that the processes under it descend from) | The last mark. A subtree's goes when nobody of it is left | |
| Exit status | The zombie | Who collects it | |

**Nothing that can sleep hangs on the last `Ref` of a `Process`.** All that is ended before *zombie*, by the process's own last thread. So a debugger or `procstat` that still has a reference keeps a small record, and nothing else.

A process names its parent, real parent, reaper and debugger without counting. **Before it leaves the tree, nobody names it any more**: at its exit its orphans, traced processes and the children it does not reap itself get others, and at its collection those that it reaps.

## Fork

A transaction. All that can fail comes first.

1. **The program's threads.** If there are others, and the memory will be copied, [gather](#gathering-the-threads) them at the boundary, as stock does. If somebody else gathers: restart.
2. **Permission and limits**: `RLIMIT_NPROC`, `kern.maxproc`, with stock's `EAGAIN`, its wait of half a second, and its log line. A place under each is taken here, before anything is made: under `maxproc` the last ten are for the privileged, and the limit of a user is by the **real** user, which the privileged are not held to. Only the refusal waits the half second (stock's also pauses for `ENOMEM` and a restart). Under the process's lock, **first note `groupSignals`, then look for signals**: with one to act on, restart.
3. **Make everything**: the memory ([fork](address-spaces.md#copy-on-write), or another `Use` for `vfork` and `RFMEM`), the descriptor table and the directories (copied, shared or new), limits, signal actions, contract, name, arguments and text vnode.
4. **Reserve an id** by stock's `fork_findpid`: the next free number below `kern.pid_max`, then from 2 on, or a random step with `kern.randompid`. None free: `EAGAIN`. Then the `Process`, whose id never changes, and the thread with its stack and register area. The thread is made and not started, and is on the child's list before anybody can see the child, so a signal that comes at once reaches it.
5. **Commit**, under the tree's lock, with the parent's lock inside:
   - if `groupSignals` has changed since step 2, or the parent must stop or end, **undo and restart**;
   - link the child to its parent, group, session and reaper; stage *alive*.
6. Give the ids to the caller, `makeReady` the child's thread, end the gathering.

- **Step 5 is what makes a signal to a group reach everyone.** If the sender was first, the parent's count has changed: fork restarts after the handler, or never. The count is the member's and not the group's, so it does not matter if a shell moves the process to another group meanwhile. A signal to the parent alone does not undo a fork, as on stock: a program with a fast timer would never finish one. If fork was first, the sender finds the child in the group.
- The steps of 2 and 5 that race are shared with the model checker (`ForkSteps.swift`).
- **Undoing** gives back all of it: what step 3 made (`Use.end` for the memory and the descriptor table), the id, the places under the limits, and the gathering. Nobody has seen the child.
- The child's thread begins in `returnToUser`, with a copy of the parent's frame and `fork`'s result for a child: 0, and on amd64 `rdx` = 1.
- **`vfork`**: the child is *borrowing*. After step 6 the parent's thread, still inside the call and with a `Ref` to the child, does this:
  1. Under its own process's lock: *park*, which counts it as at the boundary and as stopped.
  2. Wait on the child's `released` until `isBorrowing` is false, with `endsFor: .end`. That is after `execve`'s commit, or after the child **is a zombie**: `posix_spawn` in libc looks for it once, without waiting.
  3. Under its own process's lock again: if a gathering or a stop is under way, wait on `resumed` until it is over. Only then *unpark*, and return the child's id. If either wait ends for *end*, go to the way back, still parked.
  - `waitAsVforkParent` in `ForkSteps.swift` is these three steps.
  - So no signal ends that wait, not even `SIGKILL`, as on stock: the child runs on the parent's stack. *End* does, from another thread's exit or `execve`.
  - **A borrowing child does not stop.** `SIGTSTP` and its like stay pending until it gives the memory back. Otherwise ^Z between `vfork` and `execve` would leave a shell that waits for a child that nobody can continue.
- `rfork` and `pdfork` use the same code. `RFSPAWN`, which `posix_spawn` tries first, also resets the signals that have handlers in the child. `pdfork` comes in M4; its place is a claim (below).

## Execve

| # | Step | Can fail |
|---|---|---|
| 1 | Gather the other threads at the boundary. They wait there | Restart |
| 2 | Copy path, arguments and environment into kernel memory of its own: up to `ARG_MAX`, 512 KiB | `E2BIG`, `EFAULT` |
| 3 | Look the file up, check that it may run, read its first page. `#!`: once more with the interpreter | `ENOENT`, `EACCES`, `ENOEXEC`, `ENAMETOOLONG`, `ETXTBSY` |
| 4 | [Parse the ELF file](#the-elf-parser), with the **lib** parser. It may ask for more of the file than the first page | `ENOEXEC`, `EIO`, `EINVAL` |
| 5 | **Make a new address space**: segments, interpreter, stack with arguments and auxiliary vector, shared page | `ENOMEM` and others |
| 6 | Prepare a private descriptor table if it is shared, new credentials for set-user-id, a register area | `ENOMEM` |
| 7 | **Commit.** Nothing can fail from here on | |

The commit, in this order: the gathering changes from *boundary* to *end*, and the other threads end and are waited for; then the gathering is over. Swap `space`, in the process under its lock and in `Caller`, and load the new root. Close the descriptors marked close-on-exec. Reset the signal actions that had handlers, the alternate stack, the floating-point registers. Put in the descriptor table and the credentials of step 6. Set the name, the image and the contract. If it was *borrowing*, wake the parent. Set *signal* for this thread, if anything is pending. Give the frame the new program counter and stack. Last, end the old space's use and the old text vnode's.

- **The stack is written without the new space being loaded**: `space.write(at:)` faults in the new space's pages and copies through the direct map.
- **When it fails, stock differs.** Stock destroys the old memory before it maps the program. If a segment cannot be mapped, or the ELF interpreter does not exist, there is nothing to return to, and the process ends with `SIGABRT`. We could return an errno. Programs can see that, so we end the process as well, for the failures where stock does. The old memory is still whole when we decide, so this is one line.
- What a FreeBSD program finds at its start (the auxiliary vector, the stack's layout, the shared page) is FreeBSD's format. L6 supplies it through an interface that this layer defines, [`ProgramFormat`](#the-contract-of-a-process). The same interface has the signal frame, and later the core dump.

**Built** in `services/process` (Execve.swift and the files beside it) and `contract/program`. Where the steps above are not the whole of it:

- **The commit's order** is in ExecveSteps.swift, written against a world, and the model checker runs it against `_exit`, a second `execve`, `fork` and `vfork`.
- **After the gathering only one thing can fail**: a descriptor table of its own for a shared one (`rfork(RFPROC)` without `RFFDG`). Then the process is killed.
- **The format's start** gets the program's entry, the interpreter's base and the limits, the strings, the path for `AT_EXECPATH`, the new space, and a register area that it may set as a whole. It returns the address of the signal code.
- **What the bounds are** (`ARG_MAX`, `MAXDSIZ` and the like) comes from FreeBSD's headers, so L6 gives them to this layer at boot.
- **Where we differ from stock**: there is no vDSO and no `AT_KPRELOAD`; `AT_BSDFLAGS` is 0, as we have no `sigfastblock`; `AT_HWCAP` names only what the kernel saves; the only page size is 4096; a program that `fexecve` starts has no `AT_EXECPATH` and is named "(fexecv)"; the name is the last part of the path that was given.
- **Not built**: mount flags `noexec` and `nosuid`; `RLIMIT_NPROC` for a program that the kernel starts.

### The contract of a process

[Design 16](../design/16-darwin-contract.md) may add a second kind of program. These rules keep that possible, and add nothing that a program sees.

- A process has a `contract`, an enum of this layer: `.freebsd`, and `.test` for the threads that the kernel's tests at boot run as programs, which have a format of their own. Fork copies it. **It changes only at `execve`'s commit**, when no other thread is left. Each thread keeps a copy for itself in its `Caller`, so that a system call reads it without a lock.
- **`ProgramFormat` is chosen by the contract**: a table with one place for each case, filled once at boot, before there is a program. It holds plain functions of L6: the start of a program and its map's layout, the signal frame, the entry of a system call, and which signal and code a refused fault or another trap gives.
- L6's formats do not import each other, and nothing in this layer asks which contract it is, except to choose the format.

### The ELF parser

`lib/elf` follows stock's `imgact_elf.c` and `imgact_shell.c`. It takes bytes and gives values: no memory, no file, no address space. *Built*.

- **Stock reads more than the first page** when it must: program headers that are not all in it, or not at a multiple of 8; the interpreter's path; each segment of notes, of at most a page. So the parser says which bytes it needs, and `execve` reads them. A failed read of notes is no error.
- **Its order of use** for the program: `ElfHeader` from the page; `ElfImage` from the header and the program headers; the interpreter's path; `ElfNoteSearch` and its brand. All of that is before the commit. Then `ElfImage.load(base:)` and `segment(at:base:)`: stock finds those defects with the old memory gone, and each such error says so (`isAfterCommit`). Of an interpreter's file every error is that late.
- **A segment** is given as what stock maps: pages of the file, pages of zeros after them, and the bytes of one partial page to write there, which only a segment that may be written can have (else `EFAULT`). Two segments on one page are `EINVAL`. Where offset and address are at different places in their pages, stock maps the pages of each, without a word, and so do we.
- **What the parser leaves to `execve`**: the room there is for the sum of the sizes (`ENOEXEC`), addresses that a program may not have (`EINVAL`), `RLIMIT_DATA`, `RLIMIT_VMEM` and the text's limit (`ENOMEM`), the random base, the stack, and the second level of `#!`, which it tells the parser about.
- **Where we differ**: a sum of offsets, addresses or sizes that wraps is a defect, also where stock goes on with the wrapped value (a segment's offset, the entry, `AT_PHDR`, the sizes in a note). There are no Linux brands, and no 32-bit programs. Stock's kernel does not read `PT_TLS` of a program, and neither does the parser.

## Gathering the threads

One thread, the *gatherer*, needs the others out of the way: at the boundary (`fork`, `execve` 1), or ended (exit, `execve`'s commit).

1. Under the process's lock: if there is a gatherer, go to the boundary, wait there until its gathering is over, and restart. Otherwise put down who, and which of the two. Set *stop* or *end* in every other thread's `attention`, which also ends their waits. Wake `resumed`, for those that are stopped inside a wait.
2. Wait on `gathered` until all others are *parked*, or until no other is left. Nothing else ends this wait: nobody can gather a gatherer.
3. Clear the field, in every case, and wake those on `resumed`.

- **Parked** means: in `returnToUser`, or in `vfork`'s wait, counted, and touching nothing of the process until it has looked again under the process's lock. It waits on `resumed` with `endsFor: .end`. A signal does not end that wait, and is looked at afterwards. *Parked* is a mark in the process's list of threads, not a count beside it, so a thread that ends takes its mark along.
- **A thread that sleeps where only *end* ends it** is waited for, as on stock.
- **A new thread** (`thr_new`) is linked, and gets the *stop* or *end* that is under way, under one hold of the process's lock. So none slips through. In two halves, as its `attention` is the thread's own and there is no thread yet to have one: who makes it marks it as ending, under the hold that links it, if a gathering for *end* is under way; and the new thread, before its first way back, asks itself under the lock for whatever is under way, *end*, *stop* or *signal*. A gatherer counts it as soon as it is on the list, and it is neither parked nor gone until it has looked.
- **A thread that ends takes the kernel's root, empties its `Caller`, and only then leaves the list** and wakes `gathered`. So the last use of the files and the memory is the gatherer's, in its place in the order of exit. And once the gatherer goes on, the old memory is on no CPU for their sake, though they may still be on their way out.
- **With a stop at the same time** (`SIGSTOP`):
  - A thread that is stopped inside a wait is [woken by a gathering](syscall-path.md#waiting-signals-and-restarts), goes on to the boundary, and parks there.
  - Parked threads count as stopped, and so does a gatherer for *boundary* **while it waits**, on `gathered` or on `resumed`. While it runs it does not. **Whoever makes the count complete tells the parent**: the last thread that stops, or the sender of the signal, if there was nobody left to stop.
  - A gatherer for *boundary* that wakes while the process is stopped waits on `resumed` first, and then goes on, as stock's.
  - **A gatherer for *end* does not stop in the gathering**, as on stock, and does not count as stopped. *Exit* clears the stop as it becomes the gatherer, and none can come after. *`execve`'s commit* leaves it: the survivor stops in its way back, and tells the parent then.
- `SIGKILL` is a signal like others here: it cannot be blocked, and the thread that takes it becomes the gatherer for exit. If another is gathering, it waits for that and tries again; the signal stays pending until then. If that was `execve`'s commit, the new program gets it: the commit sets *signal* for its own thread, if anything is pending. **Its sender clears the stop** and wakes `resumed`, under the process's lock, and no parent hears of a continue: otherwise a stopped process could not be killed.
- **A thread that ends itself** (`thr_exit`): under the process's lock, if all others are marked as ending, it is the last, and the call returns, as on stock: libthr then calls `_exit`. Otherwise it marks itself under the same hold, so two that end at once cannot both go, and goes the same way. The call returns `threadEnds`, and [the way back](syscall-path.md#the-program-threads-record) does it.
- After its last step `returnToUser` says *never again*, and L1 calls `endCurrentThread`, which `core/exec` gets for this: today a thread ends only by returning from `run`. Before it, the thread drops its `Ref`s to the process and to itself as a program's thread. It touches neither afterwards.

## Exit

In the way back of the thread that called `_exit` or dies of a signal, with its `Caller` taken out and nothing lent. **The order is stock's**, since others see it.

1. Become the gatherer, *end*, and clear a stop. If another has it for *end*, just end: the process is exiting already, with the other's status. That one may be `execve`'s commit: then the exit is overtaken, and the new program runs. **If it is for *boundary*, wait it out and try again**: that fork or failed `execve` must not lose an exit. Waiting it out is being parked, since that gatherer waits for this thread too; a stop keeps it parked as it does any other.
2. Under both locks: stage *exiting*. From now on it takes no signals. Its pending ones are thrown away, and records of its children's `SIGCHLD` are taken off its queue.
3. Stop its timers, and wait for them. They post signals to the process, so it must still be there.
4. **Close its files**: let go of the descriptor table, its directories, and have the ender [finish](address-spaces.md#uses): another thread may have dropped the last use of a file as it ended. This may take long, and wakes readers of its pipes before the parent hears of the exit.
5. **Leave its memory**: take the kernel's root, end the use of the space.
6. End the use of the text vnode. Let go of the limits.
7. **Allocate nothing from here on.**
8. Under the tree's lock, as one step:
   - if it leads a session: the terminal is let go (what that needs of the terminal was done before, between 6 and 7, and is looked at again);
   - its children go to their reapers. Those that are zombies are announced there, with `SIGCHLD`. Traced ones are killed and go to their real parents (to the reaper, if the exiting one was the real parent too);
   - its orphans, which a debugger has, get the reaper as their real parent;
   - write status and usage into `ended`. Stage *zombie*;
   - tell the parent: `SIGCHLD`, and wake `parent.children`. If the parent ignores `SIGCHLD` or has `SA_NOCLDWAIT`, the family's reaper gets the zombie instead, and a parent that waits is woken to find `ECHILD`;
   - if it was *borrowing*: not any more, and wake `released`.

   Each process lock that this needs is taken and let go one after another, never two at once.
9. Drop the thread's `Ref`s, and return *never again* to L1.

Steps 2 to 8 and their order are `ExitSteps.swift`, which the model checker runs too. The terminals are a layer above, so they give `setSessionEnd` the function that does their part, when they start.

- **`SIGCHLD` needs no memory**: its record is made with the child, one for its whole life. It is an object of its own, and the child and a queue each have a `Ref` to it, so it cannot be freed while queued. So step 8 cannot fail. One rule keeps it safe: **the record is on the queue of the current `parent`, or on none.** It is taken off, under that parent's lock, whenever the parent changes, when the parent begins to exit, and in `wait` before the tree lets go of the child. If it is queued already when the child stops, goes on or exits, it is rewritten in place, as on stock.
- **A reaper that exits** keeps those it reaps until it is collected itself, as on stock. Then they go to its own reaper, those that are zombies with a new `SIGCHLD`. Stock sends none there, so a `wait` that already sleeps in that reaper does not wake for them.
- **A zombie can be collected while its last thread is still between 8 and 9.** That is safe: the thread has its own `Ref` until the end. The usage in `ended` was taken before, so a few microseconds are missing, as on stock.
- `SIGCHLD` arrives **before** `wait` can miss the zombie: both happen under one lock.
- Process 1 that exits is a panic, as on stock.

## Wait

`wait4`, `wait6`, `waitid`. Under the tree's lock:

1. Look through the children for one that fits (id, group, session, user, …) and has something to report: a zombie, or a child that has stopped, continued or been trapped and has not been reported.
2. A zombie, without `WNOWAIT`: **take it out of the tree here**. It is ours alone. Take its `SIGCHLD` off our queue if it is still there, as stock. Copy `ended`, add its usage to ours, leave its group, hand on those it reaps, stage *gone*, release its id's mark. After the lock: drop the tree's `Ref`.
3. No child fits, nor one that a debugger has borrowed: `ECHILD`. `WNOHANG`: 0.
4. Otherwise sleep on our own `children` list, interruptible.

- The condition and the wake-up are under one lock. Stock needs the flag `P_STATCHILD` for this, because it cannot keep its tree lock while it goes to sleep.
- All threads of a process that wait are woken together, since each may look for something else.
- **The status is copied out after the lock.** If that fails, `EFAULT`, and the zombie is gone. Stock does the same.

## Groups and job control

- **A group is orphaned by stock's flag** (`PGRP_ORPHANED`), which a signal and a terminal look at, not by a count of 0. It is set when the last member whose parent is in another group of the session leaves, moves or exits, and then, if a member is stopped, all of them get `SIGHUP` and `SIGCONT`. A group that never had such a parent is not flagged.
- `parentsOutside` is that count (stock's `pgrp_calc_jobc`), kept right at every change. A process's parent for job control is its real parent, or for one that has exited the reaper that stands in. So each process lists those for which it is that parent, and a change of its own group is a walk over one list.
- *Built*: the steps are `TreeSteps`, `GroupSteps` and `WaitSteps`, against a `TreeFamily`; `ProcessTree` is the kernel's. `Groups` and `Wait` are the calls' side, which lock and allocate.

## Debuggers, orphans and descriptors

They come in M4. The rules are fixed now, since they decide who frees a zombie.

- **A traced process belongs to its debugger**: `parent` is the debugger, `realParent` stays, and the real parent lists it among its *orphans*. So its `wait` does not say `ECHILD`, and finds nothing until the debugger is done.
- **`claims`** says who may still collect: the *parent*, by `wait`, and a *descriptor* from `pdfork`. A zombie leaves the tree when its last claim is used. A debugger that collects a traced zombie uses none: it gives the zombie back to the real parent, which gets its `SIGCHLD` then.
- If the debugger exits, its traced processes are killed (`kern.kill_on_debugger_exit`) and go back to their real parents, with `debugger` cleared. A traced **zombie** that it still holds goes to the zombie's reaper instead: stock clears `P_TRACED` at a process's own exit, and so do we.
- **A debugger that reads memory** takes a `Use` of the space under the process's lock. So exit does not wait for debuggers, as stock does with `p_lock`: the memory lives as long as somebody reads it.

## Signals, as far as M2 goes

`sh` needs: `sigaction`, `sigprocmask`, `sigsuspend`, `kill`, `sigreturn`, `sigfastblock`, `SIGCHLD`, `SIGINT`, `SIGTSTP`, `SIGTTIN`, `SIGTTOU`, `SIGCONT`, and the signals of faults.

- Which signal comes next, what it does, and what stopping and continuing do to pending ones is a **lib** state machine over values. M4's `signals-and-terminals` completes it and does not replace it.
- **Posting**: under the target's process lock. Put it into the process's pending set, choose a thread that does not block it, set *signal* in its `attention`, end its wait if it may be interrupted. `SIGCONT` and `SIGKILL` also wake stopped ones. **If every thread is parked, nobody is there to take a stop**, as when a shell's child waits in `vfork`: then the sender takes it, if its action is the default and some thread does not block it, and unless it is one of the [stops that do not happen](syscall-path.md#waiting-signals-and-restarts). It puts down `stopped` and tells the parent. It has the tree's lock, as all who send to another process. A signal to the group adds one to `groupSignals`, **after it is pending**: fork notes the count and then looks, so it finds the signal or a count that has changed. The memory for its `siginfo` is allocated without waiting, under these locks. If there is none, the signal goes without it, as on stock.
- **Parking and leaving take a stop too.** A stop that is posted just before the last thread that could take it parks, or ends, would be taken by nobody: the sender saw a thread, and the thread does not look. So a thread that parks marks itself, passes on what was sent to it, and then does what the sender does. A thread that leaves does the same. The tree's lock is held for this as for a post, to know whether the group is orphaned.
- **A stopped process acts on no signal but `SIGKILL`.** The others stay pending until `SIGCONT`. A thread clears its *signal* bit before it looks, and finds nothing to act on while the process is stopped. So **a thread that goes on after a stop sets the bit again** if something is pending that it does not block (`lookAgain`). Otherwise a signal that came during the stop is stranded. **Also when the stop is over before the thread has got to it**: `SIGCONT` may come between the look that took the stop and *stop* at the boundary, which then has nothing to wait for.
- **`SIGSTOP` is taken by a thread**, not done by the sender to threads that sleep, as stock does. So `SIGSTOP` and `SIGCONT` sent at once to a process that sleeps may tell its parent nothing, where stock tells of both. Process 1 takes no default action, a stop included.
- **The pending queue is emptied before it ends**, and more signals go without `siginfo` rather than wait for memory. Its list has one link, so taking the `SIGCHLD` record off walks it. The queue is at most 128 records and the records of children.
- **`SIGCONT` is posted with the tree's lock held**, since the parent must be told. Who sends to a process by its id has that lock anyway.
- **To a group**: under the tree's lock, each member's process lock in turn. Permission is checked for each.
- **Stopping**: every thread stops at the boundary, or inside its interruptible wait. Whoever completes the count tells the parent. That needs the tree's lock, and the parent's lock after its own is let go. So a thread that was the last lets go of its own, takes the tree's, looks under its own again whether the process is still stopped, all its threads count as stopped, and the parent was not yet told of this stop, and then posts to the parent.

### Delivery

*Built.* `Deliver` (L5) does what does not depend on the frame; `contract/program/SignalFrame` (L6, the module `SignalFrame`) has the frame, `sigreturn` and the signals of traps, for all three ISAs, and is tested on the build machine against what stock showed (`tests/oracle/signals.c`).

- **The action is taken with the signal.** `takeSignal` puts it into `TakenSignal`, so that a `sigaction` of another thread changes nothing about a delivery that has begun.
- In order: `beginDelivery` uses `maskBefore` up and says what the frame holds; the frame is written; `finishDelivery` blocks `sa_mask` and the signal (`SA_NODEFER` aside) by `changeMask`, and applies `SA_RESETHAND`. The handler then starts with the registers that stock gives it. On amd64 it also starts with a new program's floating point state, and on arm64 and riscv64 with the interrupted one.
- **`sigsuspend` and its like** leave their frame set to make the call again, put their mask in place, note the old one in `maskBefore`, and, where only a handler may end them, set `callEndsByHandler`. A delivery then moves the frame past the call and sets `EINTR` before it writes the signal's frame (`endRestartedCall`). A `ppoll` that has a result sets no such note.
- **A frame that cannot be written kills with `SIGILL`**, whatever the process does with that signal, as stock's `sigexit`.
- The frame is written field by field to the program's memory, after it has been zeroed, so no large value is on the kernel's stack and no padding shows the kernel's.
- **`sigaltstack`** is a thread's `AlternateStack`. `SA_ONSTACK` moves a delivery there when it is on and the program's stack pointer is not in it. FreeBSD has no `SS_AUTODISARM`: it is `EINVAL`, as every flag but `SS_DISABLE`. A new thread starts with its maker's, and `execve` clears it (`resetForExecution`).
- **`sigreturn`** (`signalReturn`) checks all that stock checks, then sets every register and the mask, and the call sets no result. It works on a copy of the saved registers (`ENOMEM`, which stock cannot give), so a refused frame changes nothing. riscv64 leaves `tp` as it is, as stock does. On arm64 and riscv64 a wrong record after the context is an error after the registers are back, as on stock.
- **A forced signal** (`forceSignal`, stock's `trapsignal`) is one that the thread's own instruction or call has earned. If it is caught and not blocked, a trap's handler is entered at once, without queueing. If it is blocked or ignored, it is unblocked, takes its default action, and the thread's `sigfastblock` word is forgotten.
- **`sigfastblock`**: the word and the count read from it last are the thread's. The way back reads the word before it takes signals, and `takeSignal` blocks all but `SIGKILL` and `SIGSTOP` while the count is not zero. What is held is told by the word's pending bit, and a process's signal goes to another thread. A word that cannot be read or written is forgotten and gives `SIGSEGV`. The thread itself sets *mask* when signals are held only by the word, so that the way back tells the word and no wait is ended.

What differs from stock, apart from `ENOMEM`: there are no 32-bit programs, so a frame whose `cs` or `ss` is not the 64-bit one is refused with `EINVAL` and `SIGBUS`; a frame's `fsbase` or `gsbase` outside the user half is `EINVAL`; the data segment selectors are neither reset for a handler nor taken from a frame; arm64 and riscv64 frames always say that the floating point state is valid.

## The calls

*Built*, in `contract/syscall`, with what they need in `services/process` (`CallSignals`, `CallThreads`, `CallIdentity`, `CallReapers`, `Umtx`).

- **A change of the real user moves the process's place** from one user's count to the other's, with the change and under the same lock.
- **`rfork`** without `RFPROC` that changes the descriptor table, and the forms that share a thread's state or signal actions, are `EOPNOTSUPP`.
- **`_umtx_op`** has the plain wait and wake. A private word is its address in its space. A shared one is the object and the offset, so that it is the same wherever it is mapped. Who waits there keeps a use of the object, or a later one at the same address would share the key. A thread that ends by `thr_exit` wakes those that wait on its word.
- **`sigreturn`** and the handlers are tried with real programs: the call tests give their program the code that returns from a handler, as `execve` does.

## Process 1

The kernel makes process 0 for its own threads, and process 1 as a fork of nothing, in process 0's group and session, as stock: `init` calls `setsid` and complains if that fails. Process 1 tries the paths of `init_path` in stock's order, with stock's flags. For the exit test both kernels run `/rescue/init` with `init_script`, as `./kb oracle` does now. So `init`'s own calls (`setsid`, `revoke`, `setlogin`, `reboot`, and `kenv`, by which it learns of `init_script`) belong to M2. `reboot` does what stock does, in order: signals to all from `init`, unmounting everything by force, stopping the CPUs, power off.

## Lock order

| Rank | Lock | |
|---|---|---|
| 24 | `processTree` | Before any process. Small allocations that do not wait are allowed, as below rank 40 in general |
| 26 | `process` | Never two at once |
| 30 | Objects: descriptor table, pipe, terminal | A pipe's lock never leads to a process: signals from there (`SIGPIPE`) are posted after |

- Posting a signal from the terminal: the terminal's lock is let go first. The session keeps its foreground group by `Ref`, under the tree's lock, and the group's members are looked at under it ([the terminal as built](vnode-layer.md#the-terminal-as-built)).
- `makeReady` needs rank 80, so it can be done under any of these.

## Failures

| Failure | Result |
|---|---|
| Any allocation in fork or `execve` | An errno, and nothing changed |
| Exit | Cannot fail |
| A stage that goes backwards, a process that leaves the tree while somebody names it, a process collected twice | Panic with the family |

## Tests

| Where | What |
|---|---|
| Host | The tree with random forks, exits, waits, debuggers and reapers, against a plain model: each zombie is collected once, by the one that stock's rules name. The id table. The signal machine, against cases recorded on stock |
| Host | The ELF parser: a case for each rule; every program, library and script of the stock world (skipped without one); fuzzing, each file also read by a plain model |
| Checker | Below |
| Kernel, 4 CPUs | Fork bombs with a limit, that are killed by group; parents and children that exit at once; `execve` and `_exit` from many threads; failing allocations. Then: no process, frame, stack or descriptor is left |
| Call tests | Each call, on both kernels, with the order of `SIGCHLD`, `wait` and the end of a pipe |

| Model | Planted bugs |
|---|---|
| A parent and a child that exit, a reaper that waits | The parent told outside the lock; the zombie not announced to its new parent |
| Two waiters, one zombie | Taken out after the lock is released |
| A signal to a group against a fork, and against a move to another group | The look for signals before the count is noted; a count in the group |
| Gathering against sleep, a second gatherer, an exit, a stop, and a new thread | `attention` set before the field; no count for a thread that ends itself; an exit that gives way to a fork; a new thread without the bit; the list left before the kernel's root is taken; a parked thread that looks at signals first; nobody who tells the parent; `SIGKILL` that leaves the stop; a stop while all are parked; a gathering that does not wake those stopped in a wait |
| `vfork`'s parent against `execve`, exit and a gathering | Woken before the memory is given back; woken before the zombie is there |
| The `SIGCHLD` record, with a parent that exits | On two queues; freed while queued; still queued when collected |

## Jobs

| Job | Files in `services/process/` | Needs |
|---|---|---|
| Shared, first, by one hand | The types above with all their wait lists, `ProcessTree`, `TreeCell`, `SignalRecord`, `SignalState` with its values in `lib/signals`, `isBorrowing` | `syscall-path`'s shared 1; the shared jobs of `address-spaces` and `vnode-layer` |
| Signals, their core | `lib/signals`: which comes next and what it does; `Post`, passing a signal on, the `SIGCHLD` record at work | Shared |
| The tree | `ProcessTree`, `ProcessId`, `Groups` (`setsid`, `setpgid`, `tcsetpgrp`'s part, `kill` to one, a group and all), `Wait`; host tests and model | Shared; signals' core; waits and attention |
| Threads of a program | `ProgramThread`, `Gather`, `Stop`, `ReturnToUser`, `LookAtAttention`. *Built*; `Caller`, `Contract` and the table of `ProgramFormat` too, given by `setProgramFormat` | The same |
| Fork and exit | `Fork` with the wait of `vfork`, `Exit`, `Places`; `ForkSteps` and `ExitSteps` for the model. *Built* | All above; address spaces; descriptor tables |
| Signals, their delivery | `Deliver`, `contract/program/SignalFrame`, `sigreturn` | Threads of a program |
| Execve | `lib/elf`, `Execve`; `contract/program/` for the stack and shared page | Threads of a program, signals' core, address spaces, vnodes, descriptor tables |
| Calls | `contract/syscall/Process.swift`, `Signals.swift` | Each |

## Left out

- A process's nice value is kept, given to its children and reported, and the scheduler does not look at it yet. Stock also gives a child its parent's CPUs: with the calls that change them.
- CPU time and the other counts of `getrusage`, `wait4` and `wait6` are zeros: nothing accounts them yet.
- `thr_create`, which no program of stock's calls, `pdfork`, a thread's name (checked and thrown away), `UMTX_ABSTIME` and the 32-bit forms of `_umtx_op`.
- `rfork` without `RFPROC`, which changes what the caller itself shares; `RFHIGHPID`, `RFSIGSHARE`, and `PDEATHSIG`.
- `ptrace`, `procdesc`, `procctl` beyond the reaper, `thr_new` beyond what the tests need, `umtx` beyond a plain wait and wake, jails, `rctl`, accounting, core dumps: M4.
- Whole job control and terminals: M4. M2 has a console terminal in canonical and raw mode, with one session.

## What the owner decided

1. **One lock for the process tree** instead of one for each subtree, against HLD 10. *Recommended*, and 10 is corrected.
2. **A failed `execve` kills the process where stock's does**, though ours could return. *Recommended*: a program can see it, so it is contract.
3. **M2 runs the real `/rescue/init`**, and not `sh` as process 1. *Recommended*: a few more calls, but the same start on both kernels.

## What the first review changed

Fable found nine errors and ten gaps. The largest: an exit was lost if another thread was forking; ^Z could hang a shell whose child was between `vfork` and `execve`; a process could not be killed while one thread waited in `vfork`; the record of a `SIGCHLD` could be on two queues, or freed while queued; the old memory could be freed under a thread on its last steps.

What gathering does with stops, new threads and other gatherers is now written out. The descriptor table is a `Use`.

**The review of all four together** found that files could be closed after the parent had been told of the exit, by a thread on its last steps.

**The second round** found seven errors. A signal to a group could still miss a child, because fork looked for signals before it noted the count. A stopped process could not be killed. Nobody told the shell of a stop if all threads were waiting already. The `SIGCHLD` record was behind the wrong lock. *Parked* is now one state with one rule, and endings run only in the way back.
