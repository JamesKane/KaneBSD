# LLD: `syscall-path`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Not built yet.* M2. High-level designs: [13 The FreeBSD contract](../design/13-contract.md), [10 Processes and security](../design/10-process-security.md). It builds on [`abi-import`](abi-import.md), [`kernel-layout`](kernel-layout.md) and [`threads`](threads.md). Its sisters are [`address-spaces`](address-spaces.md), [`process-lifecycle`](process-lifecycle.md) and [`vnode-layer`](vnode-layer.md).

**Purpose.** One pattern for every system call: from the trap, through decoding, permission and the service, back to the program's registers. And the way back to a program, which signals, stops and exits all use.

## What the experiment showed

Compiled on 2026-12-24 with Swift 6.4.4 and the kernel's flags, on three ISAs, at `-Onone` and `-Osize`.

| Question | Answer |
|---|---|
| Can each call be a type, and one generic function run them all? | Yes. A `switch` over the generated numbers calls `enter(Close.self, …)`. At `-Osize` a simple call is inlined into it |
| Does it count references? | None in the code of the shapes, read on amd64. `Caller` belongs to the thread, and is lent to each call |
| Can `Caller` stay in the thread and be lent as `inout`, with no `unsafe` in L5 and L6? | Yes: `ThreadOwned<Value>` in `core/exec` checks that the thread is the owner, and that the value is not lent already. *Built*. A new thread calls `adopt` first, since another has made the value |
| Can typed throws carry a result that is no errno? | Yes: `throws(Failure)`, an enum of our own. Swift does not turn an `Errno` into one by itself, so there is one helper, `or { … }` |

## What stock does, by its source

Read in `freebsd-src`, and traced on stock with `truss`.

| | amd64 | arm64 | riscv64 |
|---|---|---|---|
| Number | `rax` | `x8` | `t0` |
| Arguments | `rdi rsi rdx r10 r8 r9`, then the stack from `rsp + 8` | `x0`–`x7` | `a0`–`a7` |
| Success | Carry clear, `rax`, `rdx` | Carry clear, `x0`, `x1` | `t0` = 0, `a0`, `a1` |
| Error | Carry set, `rax` | Carry set, `x0` | `t0` = 1, `a0` |
| Second result, if the call sets none | `rdx` as it was | 0 | 0 |
| Restart | `rip` back over the instruction, `r10` = `rcx`, and a full return | `elr` − 4 | `sepc` − 4 |

- Calls 0 (`syscall`) and 198 (`__syscall`) take the real number as their first argument, and the others move down by one.
- The order: fetch the arguments, `ktrace`, `ptrace`'s stop, capability mode, the call, the result into the registers, the way back's work, `ktrace`, `ptrace`'s stop. A program sees it: a bad stack pointer gives `EFAULT` before capability mode gives `ECAPMODE`.
- **A bad pointer is found late**, when the copy is made, after the call's other checks. `close(-1)` and `fstatat` with a bad path and a bad flag show which came first. So decoding does not check that memory can be reached.
- A number that does not exist gives `ENOSYS`, and the signal `SIGSYS`.

## The steps

| # | Step | Where | Interrupts |
|---|---|---|---|
| 1 | Save the full trap frame. Go to the thread's stack. On riscv64, move `sepc` past the instruction | L1, assembly and `Trap+*.swift` | Masked |
| 2 | Make the thread's `Sleepable`, which lives until step 10. Turn interrupts on | L1, `Trap.swift` | On from here |
| 3 | Lend the thread's `Caller`, up to step 9. Take a new credential, if the process has one | L5, `withCaller` | |
| 4 | `SyscallEntry`: number and words out of the frame; undo calls 0 and 198. On amd64, words beyond the registers are copied in from `rsp + 8`, if the generated table says that the call has so many. That copy's `EFAULT` comes before the hooks and capability mode, without `SIGSYS`, as stock | L6, one function for each ISA | |
| 5 | Hook *raw*: `ktrace`'s record, `ptrace`'s stop. The debugger may change number and words, so step 4 is done again after a stop | L6 | |
| 6 | Capability mode, by the generated table. A number past the end of FreeBSD's table passes, and gets `ENOSYS` as on stock. A number inside it that has no name of ours (0 and 198 after step 4, the obsolete ones, those of old releases) is refused, as stock refuses them | L6 | |
| 7 | `C(words)`: decode. Then `perform`: copies in, permission, the service, copies out | L6 calls L5 | |
| 8 | `Reply` or `Failure` into the frame | L6, one function for each ISA | |
| 9 | Hook *result* | L6 | |
| 10 | [The way back](#the-way-back-to-a-program) | L5 decides, L1 leaves | Masked at the end |

- **Between steps 2 and 4 L5 chooses the contract.** `setSystemCallEntry` takes one function for each boot. It is L5's: it lends the `Caller` and calls the entry of the thread's [`ProgramFormat`](process-lifecycle.md#the-contract-of-a-process), which is steps 4 to 9. Today there is one format, FreeBSD's. Traps and refused faults go the same way.
- **An `Errno` stays typed until L6 encodes it**: in step 8, and wherever a call copies one out as data, such as `SO_ERROR` or a `kevent`. No service writes its number into memory that a program reads.
- **The frame is always the full one**, as in stock. `fork`, signals and debuggers need all registers, and the cost is a few stores.
- amd64 leaves with `sysretq` when the frame is as `syscall` left it, and with `iretq` when the frame's *full* mark is set: `UserFrame` sets it at every change of the frame except a plain result, so after a restart, `execve`, `sigreturn`, a signal, or a debugger. **A `rip` that is not canonical goes back by neither**: `sysretq` would fault in the kernel with the program's stack pointer, and `iretq` faults in the kernel too on Intel's CPUs. The way back finds it first and reports a protection fault of the program's to `trapped`. `trap.S` refuses it for `sysretq` once more. What `sysretq` leaves in `rcx`, `r8` to `r11` is as on stock: `rip`, zeros, `rflags`.
- **The second result on amd64** is why `Reply` tells one value from two: with one, `rdx` stays as it was.

## A call is a type

```swift
// [kernel] sketch, L6
public protocol CallDecoding {
    init(_ words: borrowing SyscallWords) throws(Errno)          // decode: nothing here can sleep
}
protocol SystemCall: CallDecoding {
    static var restarts: Bool { get }                            // may it begin again after a signal?
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply
}
public enum Reply { case value(UInt), pair(UInt, UInt), registersAreSet, processEnds(ExitStatus), threadEnds }

// core/exec, beside `WaitEnd`, so that every service can throw it
public enum Failure: Error { case errno(Errno), interrupted(restart: Bool), overFileLimit }     // the last: EFBIG and SIGXFSZ
// L5, services/process
public struct Caller: ~Copyable {                       // one for each program thread
    public let thread: Int32
    public let process: Ref<Process>
    public var contract: Contract                       // these three are the process's, taken anew when it has others
    public var space: Use<AddressSpace>
    public var file: FileCaller                         // declared by `services/vfs`, which is below this module:
                                                        //   files: Use<DescriptorTable>
                                                        //   directories: Use<Directories>: root, current directory, umask
                                                        //   credential: Ref<Credential>, the one the call began with
                                                        //   limits: Ref<Limits>, taken anew with it, as stock
}
// The registers of the program: `withUserFrame`, of `core/exec`.
```

- **The decoders are apart from what the calls do** (`contract/syscall/decode/` and `calls/`), so the host's tests compile them without a kernel. A call's file extends the decoded type with `perform`.
- **`read`, `write` and their sisters take as much of a buffer as lies below the end of the user half.** Stock finds the end when the copy gets there, so `read(fd, buffer, 1 << 62)` of a short file succeeds. A start past the end becomes 0, where nothing is mapped, so that the copy fails in its place.
- **`cap_enter` brings the other threads to their boundaries** before it changes the credential, as stock's `thread_single`, and goes by `.interrupted(restart: true)` if another is gathering.
- `ERESTART` and `EJUSTRETURN` are gone: they are `.interrupted(restart: true)` and `.registersAreSet`. A service throws `Errno`, or `Failure` if it may wait for long.
- **The `switch` over the generated `Syscall` enum has no `default`.** A number without a type is in one list, `notBuilt`, by name. So a new entry in FreeBSD's table does not compile until somebody has decided.
- **All that `Caller` has is refreshed in step 3**, by comparing one generation of the process, as stock's `td_ucred`. So a call sees one credential from start to end. Nobody posts it. Whoever changes the process's credential, limits, contract, memory or tables says so under its lock (`lentHasChanged`).
- **The file layer takes a `FileCaller`** and cannot name `Caller`. What stands above it, such as the terminal, finds the process through the current `ProgramThread`, whose reference to it is a constant, so nothing is lent twice. `caller.files` and its sisters lead to `caller.file`. Capability mode is a flag in the credential, as on stock.
- **`SIGPIPE` and `SIGXFSZ`** are posted by the calls (`write` and its sisters, `truncate`), which see `EPIPE`, or `Failure.overFileLimit`. A plain `EFBIG` has no signal. The file layer posts nothing.
- **No call counts references** for what the thread has already. `execve` refreshes its `Caller` in its commit, and exit empties it, so nothing after them can reach the old values.
- A call whose restart depends on its arguments (`fcntl`, `ioctl`, `_umtx_op`) has `restarts` true, and turns `interrupted` into `EINTR` itself.
- A call's type holds decoded values only: flags as `BitFlags`, descriptors as `Descriptor`, user addresses as `UserInput` and its sisters, never a raw word. L5 never sees a `SyscallWords`.

### The program thread's record

```text
Thread (core/exec) ── user: UserSide ─── registers' area, the root, the address of its AddressSpace, whether its frame is lent
      └── body object: ProgramThread (L5) ── ThreadOwned<Caller>, signal mask and pending set
```

- **A trap finds it** through the current thread: `core/exec` keeps the address of the program's object, and lends it. Its type needs no check: `services/process` makes the kernel's only `Programs<ProgramThread>`, and objects are given to threads and lent again through that alone. With it come `lookAtAttention` and `returnToUser`, as code words. L5 needs no `unsafe`.
- **`UserSide`** is a part of `Thread`: atomic words, changed only by the thread itself, with interrupts masked.
- **A fault inside a copy** happens while `Caller` is lent. The handler does not need it: it takes the space from `UserSide`. The `Use` in `Caller` keeps that space alive, and `execve` changes both together.
- **The frame** is always at the same place, at the top of the thread's stack. So `withUserFrame` needs no pointer to be handed around. It is the **only** way to the frame, for `enter` and `returnToUser` too: two `inout` to the same memory would break Swift's rules without a word from the compiler.
- **The way back lends `Caller` anew**, after step 9 has given it up. Signals and stops use it there.
- **Endings happen in one place.** `_exit` and `thr_exit` return `processEnds` or `threadEnds`. `enter` notes which, with the status, in the `ProgramThread`, and sets *end* for its own thread, so that the way back is taken. There the *end* step looks at the note first; without one, somebody else is gathering. A fatal signal leaves the same note and sets the same bit, and the loop comes round again. There nothing is lent, `Caller` is emptied, and [exit](process-lifecycle.md#exit) runs. At its end `returnToUser` says *never again*, and L1, which made the `Sleepable`, gives it to `endCurrentThread(_: consuming Sleepable) -> Never`, which drops the `ProgramThread` and joins the usual end of a thread.

**Which unknown bits are refused, and with which errno, differs by call.** The decoder of each says so, and its call test shows it on stock. Where stock checks a flag after something that can fail differently, the check belongs in `perform`, in stock's place.

## Memory of the program

One file in `core/mem`, `UserMemory.swift`, touches it. It has `unsafe`; L5 and L6 do not. `UserInput` and its sisters move from `contract/abi` to `foundation`, since lower layers name them.

```swift
public struct UserRange { public init(_ start: UInt, count: Int) throws(Errno) }     // no overflow, inside the user half: EFAULT
extension AddressSpace {        // of the running thread, which is checked
    func copyIn(_ from: UserRange, into: inout MutableRawSpan, _: inout Sleepable) throws(Errno)
    func copyOut(_ bytes: RawSpan, to: UserRange, _: inout Sleepable) throws(Errno)
    func copyInString(_ from: UserInput, into: inout MutableRawSpan, _: inout Sleepable) throws(Errno) -> Int
    func read<T: BitwiseCopyable>(_: T.Type, _ from: UserInput, _: inout Sleepable) throws(Errno) -> T
    func fetch, store, compareExchange      // one word, for umtx and fork's pointers
    func hold(_ range: UserRange, _ wanted: Wanted, _: inout Sleepable) -> HeldPages      // as many as it can
}
```

- **A copy may fault.** The handler sees that the program counter is in `.fixups` and that the faulting address is a user's (a kernel address there is a panic), makes a `Sleepable` (the copy was given one, so its caller may sleep), turns interrupts on, and calls the fault code. If that says no, it goes on at the fixup, and the copy throws `EFAULT`. A thread that must end gets that too, and nobody sees it.
- **Nothing that a fault may need is held during a copy**: no spin lock, no vnode lock, no address-space lock, interrupts on, not pinned. The `Sleepable` says most of that, but `withInterruptsMasked` asks for no token, so code could still have one. Each copy checks all of it, not only when it faults. The [lock order](threads.md#lock-order) has a row for it.
- So data that a filesystem moves under its vnode's lock goes through **`HeldPages`**: at most 16 pages at a time, as stock's `io_hold_cnt`, faulted in and held before the lock is taken, and written through the direct map. **It holds as many pages as it can, and is no error**: `EFAULT` comes when the data reaches a page that could not be held. So `read` at the end of a file returns 0 for any buffer, and a short file fits into a buffer whose second page is missing, as on stock.
- *Built* as methods of `AddressSpace`, which check that it is the running thread's.
- **`read` is for types that have a value for every pattern of bits**, as C's structures of integers. One with a `Bool` or an enumeration would let the program make a value that cannot be. Swift does not check this.
- **A compare and exchange is one attempt.** On arm64 and riscv64 it may store nothing although it found what was expected: whoever calls looks at whether to stop, and tries again.
- **A structure is read once.** `read` copies it to a local, and the decoder parses that. Two reads of one user address in one call are a bug, since the program may change it between them.
- **A `UserRange` is made where stock copies**, never in a decoder: a call that copies nothing must not fail for a bad address. For a count of 0, amd64 looks at the address, and arm64 and riscv64 do not, as stock.
- SMAP, PAN and SUM: opened only inside the copy routines, which are assembly. **A trap inside one must close them again**, or the next thread inherits them. riscv64 does so. amd64 needs `clac` at the common entry and `AC` in `SFMASK`; arm64 needs `SPAN` clear in `SCTLR_EL1`. Tested with an interrupt inside a copy that switches threads.
- **SMEP on amd64**: `CR4.SMEP`, where the CPU has it, and set on every CPU with SMAP. Without it the kernel could *execute* a program's page, which no bit of an entry forbids. The entries of arm64 (PXN) and riscv64 (U) do.

## Permission

```swift
public struct Authorized<Action: ProtectedAction>: ~Copyable { … }     // only `authorize` makes one
public func authorize<A: ProtectedAction>(_ action: A, _ credential: borrowing Credential,
                                          on object: borrowing A.Object) throws(Errno) -> Authorized<A>
```

- An operation of L5 that needs permission takes the token, `consuming`. Leaving out the check does not compile. That is [10](../design/10-process-security.md)'s rule, and its **shape is fixed now**: M2 writes the base rule only (owner, group, mode, superuser, the privilege names). Jail, MAC and audit come in M4, inside `authorize`, and change no caller.
- The token names its action's type, not the object. That it is used for the object it was made for is checked in a debug build, by the object's address.
- The type does not say how much `access` allowed, or which privilege was used. So an operation that takes such a token looks at `token.action` first, and a wrong one is a panic.
- *Built* in `services/security`. A credential never changes: each call that changes who a process is makes a new one by stock's rules. So does `execve` (`running`, for set-ID programs and the saved identities), and `access` for its one look (`actingAsReal`). The limits of `cap_ioctls_limit` and `cap_fcntls_limit` come with the descriptor table.
- **Descriptors**: `caller.files` is the thread's table. `file(fd, needing: .read, …)` returns the file with the rights that were asked for. There is no lookup without rights. `EBADF` comes first, then `ENOTCAPABLE`, as in stock.
- **Capability mode is real in M2**: `sh` and its tools call `cap_enter`, `cap_rights_limit`, `cap_ioctls_limit` and `cap_fcntls_limit`.

## Three calls on paper

**One simple call: `close`.**

```swift
struct Close: SystemCall {
    let descriptor: Descriptor
    init(_ words: borrowing SyscallWords) throws(Errno) { descriptor = Descriptor(words[0]) }
    static var restarts: Bool { false }        // the descriptor is gone already, so a restart could close another
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let slot = try or { () throws(Errno) in try caller.files.take(descriptor, &context) }      // EBADF
        try or { () throws(Errno) in try slot.close(&context) }          // the file's own errno, with the slot already free
        return .value(0)
    }
}
```

**One with structures: `fstatat(fd, path, buf, flag)`.**

| Step | Stock's errno, in stock's order |
|---|---|
| Decode: the flag word | `EINVAL` for unknown bits |
| `path` copied in, at most 1024 bytes | `EFAULT`, `ENAMETOOLONG` |
| Lookup from `fd`, with the right `fstat` | `EBADF`, `ENOTCAPABLE`, `ENOTDIR`, `ENOENT`, `EACCES`, `ELOOP` |
| `status` of the vnode, under its shared lock, into **our** `FileStatus` | The filesystem's |
| L6 renders `FileStatus` as a `Record<stat>`, zeroed first | `ENOMEM` never: the record is on the kernel stack |
| Copy out | `EFAULT`, last |

The lookup and the vnode's use end before the copy. L5 returns `FileStatus`; only L6 knows `struct stat`.

**One with an `ioctl`: `ioctl(0, TIOCGWINSZ, &size)`.**

1. Decode: the number is cut to 32 bits, and becomes an `Ioctl` with its direction and size. `ENOTTY` if it has no direction bit, more than 8 KiB, or is *void* with a size that is neither 0 nor 4. With 4, the argument is the value itself. A direction with size 0 is refused too, except *in* on amd64, whose `GENERIC` has the old options that allow it.
2. A buffer of the stated size, on the stack up to 128 bytes and else allocated. For *in*, copied in: **before the descriptor is looked at**, as stock. For *out* alone, zeroed.
3. The file, needing the right `ioctl`, and the number must be in the descriptor's own list if it has one: `ENOTCAPABLE`. Then `EBADF` for a file that is open for neither reading nor writing.
4. `file.control(number, &buffer, &caller.file, &context)`. L5 passes the number on as a plain `ControlCode`, from `foundation`. The numbers for every file (`FIOCLEX`, …) are answered first. `FIONBIO` and `FIOASYNC` go on to the file's table when they change something, and its error counts. The rest go to the file's table, here the terminal's. **The terminal's decoder is in L6**: it turns `TIOCGWINSZ` into `terminal.windowSize`, and renders `struct winsize`. L5's terminal has typed functions and knows no number.
5. For *out*, copied out **only on success**.

So the file's method table has a `control` that L6 supplies when it registers the kind of file. That is an upward call through an interface that L5 defines, as the [architecture](../architecture.md) allows.

## What is not built yet

| State | Result | Also |
|---|---|---|
| Not in FreeBSD's table | `ENOSYS` and `SIGSYS` | As stock |
| Left out by decision | As a stock kernel without that feature | A line in the list of omissions |
| Not yet built | `ENOSYS` and `SIGSYS` | One log line for each number and program, with both names. The first 128 such pairs are remembered and logged |
| An `ioctl`, `fcntl` or `sysctl` nobody has built | Stock's errno for an unknown one | One log line |

`SIGSYS` is not sent when `kern.signosys` is 0. The list `notBuilt` is the last case of the `switch`, and a call is built by moving its name to a case of its own. A number that has no name in the generated enum answers as *not in FreeBSD's table*, without a log line.

`kern.signosys`, which turns the signal off, is honoured.

### The file system's calls

A decoder for each is in `contract/syscall/decode/` (`PathWords`, `StatusWords`, `DescriptorWords`), and what it does in `calls/` (`Paths`, `Status`, `Descriptors`, `Control`, `Capabilities`). `calls/Support.swift` is what they share: the path's copy, the start of its walk, and the capability rights of each. Not built, and why:

- **`poll`, `ppoll`, `select`, `pselect`**: a thread waits on one wait list, and these wait on many. It needs a design: what a file registers a waiter with (stock's `selinfo`), and who takes the registrations back.
- **POSIX record locks** (`fcntl`'s `F_SETLK` and its sisters): `EINVAL` and a log line.
- **`O_PATH`, `O_NAMEDATTR`**: `EINVAL`. **`F_KINFO`**, the owners of `SIGIO`, `renameat2`'s exchange, block devices and whiteouts in `mknodat`: refused.
- **`mount`, `nmount`, `unmount`, `__realpathat`, `posix_fadvise`, `posix_fallocate`**: `init` does not need them for a shell, since the kernel mounts `devfs` itself.

## Waiting, signals and restarts

`threads` gets a wait that something else than its condition can end:

```swift
public enum WaitEnd: Error { case timedOut, interrupted(restart: Bool) }
public enum EndsFor { case never, end, signals }
lock.wait(&context, reason:, deadline:) { … }                        // as today: throws(Errno), only ETIMEDOUT
lock.wait(&context, reason:, deadline:, endsFor: .signals) { … }     // throws(WaitEnd). Each call maps `timedOut` itself
```

- **`attention`** is one atomic word in each thread: bits for *signal*, *stop*, *end*, *traced*, and *mask*. Anybody may set one, but *mask* only the thread itself. Only the thread itself clears them. It sets *signal* itself when it changes its mask (`sigprocmask`, `sigsuspend`, `sigreturn`) and a pending signal is no longer blocked.
- **A signal to the process must not be stranded with one thread.** The bit is set for one, which may end, or block the signal, before it looks. So whoever leaves the process's list of threads, or blocks a signal that is pending for the process, sets *signal* for another thread that does not block it, and ends its wait, under the same hold of the process's lock. Stock does this in `reschedule_signals`.
- `wait`'s word gets one state more, *interrupted*. Beside *waiting*, **in the same word**, stand the bits that may end this wait: `endsFor` as a mask. Whoever wants the thread's attention exchanges exactly the word it has read for *interrupted*, by the same rule as a timeout: one exchange decides who has woken it.
- **The word**: the state in the low byte, the mask above it. **Everybody who ends a wait** (a waker, the timer, a poster) loads the word, looks at its state, and exchanges exactly what it has read. The code of M1 exchanges the bare *waiting*, which would never match a wait with a mask: `WaitList`, `Switch`, and the checker's world change together.
- The mask of a thread that waits for a `SleepLock` is 0. Nothing ends such a wait early, which the proof of lending needs. The same holds for the writer of a `SharedLock`.

| The thread goes to sleep, under the object's lock | Somebody wants its attention |
|---|---|
| 1. Store `wait` = *waiting* with the mask | 1. Set the bit in `attention` |
| 2. Load `attention`, through the mask. If it is not 0, exchange `wait` for *none*. **If that succeeds**, it is not asleep and on no list: go on as after an interruption. If it fails, somebody has woken it and will make it ready, so it goes on to sleep like any other | 2. Load `wait`. If it is *waiting* and the bit is in its mask, exchange it for *interrupted*, and `makeReady` on success |
| 3. Join the list, arm the timer, `reschedule(.block)` | |

The stores and loads of `wait` and `attention` are sequentially consistent, so one of the two sees the other. `threads` stores `wait` relaxed today, which changes. The poster holds the process's lock, under which a thread leaves its process, so the thread is still there. A poster that is late may end the *next* wait. That is harmless, since the thread looks why.

*Built* in `core/exec`, with the models *Attention*. A deadline that has passed ends a wait without a look; an interruption is looked at first, also when the time is over.

**After an interruption** the thread leaves the wait list **and takes its timer out**, and asks its condition once more. If that is still nil, it lets go of the object's lock, and `core/exec` calls `lookAtAttention`. That is an interface that `core/exec` defines and `process-lifecycle`'s *threads of a program* supply:

| It finds, in this order | Then |
|---|---|
| *end*, or a gathering at the boundary by **another** thread | `interrupted(restart: true)`. For a gathering the thread sets *stop* for itself again, since it may have cleared it in the third row, and only the bit makes it park. After a fork by another thread the call does go on, so a call that never restarts gives `EINTR`, as on stock |
| *signal*, and the next one is a stop by its default action | Take it here, as stock: set *stop* in all threads, and go to the next row. See below for those that do not stop |
| *stop* or *traced* | Clear the bit, stop here, look again when it may go on |
| *signal*, and there is one that would be acted on | `interrupted(restart:)`, by that signal's `SA_RESTART`. The bit stays set, for the boundary. It is the signal that would be delivered first at this moment |
| *signal*, and there is none any more, or it is ignored | Clear the bit, under the process's lock |
| Nothing is left | Wait again, with the same deadline. The program does not notice, as on stock: `sigsuspend` and `nanosleep` go on after ^Z and `fg` |

**Stops that do not happen**, whoever takes the signal, a thread or its sender. If the process is stopped already, there is nothing to do and nobody to tell. If it is exiting, or a terminal's stop meets an orphaned group, the signal is thrown away. If the process *borrows* its memory (`vfork`), it stays pending but **counts as none**, here, at the boundary and in fork's look, and the bit is cleared. `execve`'s commit sets *signal* again for its thread if anything is pending.

**"Stop here"** is a wait on the process's `resumed`, with `endsFor: .end`, until it is not stopped any more **or another thread is gathering**. Then the table is gone through again from its top.

A wait with `endsFor: .end` ends for *end* only. A gathering at the boundary waits until it is over by itself, as stock does for a sleep that is not interruptible.

Then `enter` applies the call's own rule: if `C.restarts` is false, or `restart` is false, it is `EINTR`. Otherwise the frame is set to run the instruction again.

- **What a waker gives must be in the object**, not in the choice of whom it woke: a stopped thread has left the wait list, while on stock it stays on it. `umtx` keeps its waiters in queue entries of its own, for this reason.
- A call that has done part of its work returns that part, and not the interruption. `read`, `write` and their sisters follow it.
- **A wait with `endsFor: .signals` holds nothing that others wait for**: no sleep lock, no range or offset of a file, no write section. Otherwise a stopped process would keep others out. It is checked, by one list in each thread of what it holds: sleep locks, vnodes, ranges, the offset, the write section. The lock order is checked with the same list. Locks without an order are only counted there, which is enough for this rule and for theirs: such a lock is held alone.
- Timers of a program (`setitimer`) post their signal from their handler, under the process's lock: `fire` runs with no lock held.

## The way back to a program

Every return to a program ends here: from a call, a fault, and an interrupt that arrived while it ran.

```text
with interrupts masked, for ever:
    if needsReschedule:        what `Pinned.take` does for its bits, begin again
    if attention is not 0:     interrupts on; L5's returnToUser(&context); interrupts masked; begin again
    leave
```

- `returnToUser` does, in this order: *end*; *signal*; *mask*; *stop* and *traced*. It is stock's order for all that a program can see. It clears a bit **before** it looks at what the bit stands for, so that a poster who comes later sets it again. *Signal* is set and cleared under the process's lock.
- **The *mask* bit**: `sigsuspend`, `ppoll` and `pselect` note the old signal mask, put theirs in its place, and set this bit, so that the old one returns even if nothing happened. No wait ends for it: it is in no mask of `endsFor`. **A delivery uses the note up**: the old mask goes into the signal's frame, and the handler runs with the call's own mask and its `sa_mask`. If the note is still there at the *mask* step, that step puts the old mask back.
- **`sigsuspend` returns only after a handler has run**, as on stock. So its frame is always left set to make the call again, and a delivery that uses its note turns that into `EINTR`, whatever `SA_RESTART` says. Without a delivery the call is made again: after a fork by another thread, or if another thread took the signal.
- **To reach a thread that runs in its program**: set the bit, then load `onCpu`. If it is another CPU, send `reschedule`. Whoever picks a thread stores `onCpu` first, and loads `attention` later, on its way out. All are sequentially consistent (the store of `onCpu` in `Switch.swift` is relaxed today, and changes), so either the poster sees the CPU, or the thread sees the bit. An interrupt that arrives after the thread has left that CPU does no harm.
- The frame is a value on the thread's stack. `ptrace` and signals change it through one type, `UserFrame`, that checks what a program may set: stock's rules for `rflags`, segments, `spsr` and `sstatus`.

## Registers that the kernel does not use

The kernel is compiled without floating-point code, so a program's floating-point and vector registers stay in the CPU while its thread is in the kernel.

- **Saved when a program's thread leaves its CPU, restored when it gets one.** Not lazily: that costs a trap, and has leaked registers between processes on real CPUs.
- The area is allocated with the thread, in the size the CPU reports. On amd64 with `XSAVE`, on arm64 the 32 registers of FP/SIMD (SVE is off), on riscv64 the `D` registers.
- The same step moves `fs.base` and `gs.base` on amd64 and `tpidr_el0` on arm64. On riscv64 `tp` is in the frame.
- `fork` saves first and copies the area. `execve` resets it. The signal frame holds a copy.
- `core/exec` knows the area and the root as parts of [`UserSide`](#the-program-threads-record). They are 0 for a kernel thread. A switch calls L1's `leaveUser` and `enterUser` with it.
- On arm64 `CPACR_EL1.FPEN` is open to the kernel too: no value opens it to programs alone. The kernel is compiled without these registers.

## Hooks for tracing

Three points, fixed now: *raw* (number and words), *decoded* (the call's type and value), *result*. Each is one test of one word in the process that is 0 when nobody listens. The debugger sees the result in the registers, as on stock, so *result* comes after step 8. The word is `Process.tracing`. M2 fills only *raw* and *result*, for the boot option `debug.kane.log_calls`, which logs the calls of every program. `ktrace`, `ptrace`, audit and DTrace use the same points in M4.

## Failures

| Failure | Result |
|---|---|
| Memory for a buffer | `ENOMEM`; where stock waits for memory, we wait too, and may be interrupted by *end* only |
| A copy faults | `EFAULT`, at the place where stock finds it |
| A panic or trap in the kernel during a call | The panic names the call and the program |
| A call returns with a lock held, interrupts masked, or pinned | Panic at the boundary, in a debug build, as stock's `userret` |

*Left for later:*

- **Hardware breakpoints (`ptrace`, M4).** On amd64 a breakpoint on the data of a `mov %ss` that is followed by `syscall` traps at the kernel's first instruction. The entry takes only a single step there. No program can set a debug register until then.
- **A machine check or an `SError` while a program runs** panics, although it may be the program's alone.

## Tests

| Where | What |
|---|---|
| Host | Every decoder with every bit of its flag words; for the three ISAs, which register or stack word is which argument, and what an answer makes of the frame. That the registers named are the machine's is shown by the call tests, on all three |
| **Call tests** | A static program, built once with stock's toolchain and run on **both** kernels. For each call: its results, errnos and their order, with bad pointers, bad descriptors, unknown bits, and in capability mode. The transcripts must match. A call without such a test does not count as built. Until `execve` exists, the kernel carries the program and stock's transcript, and `image/CallTest.swift` runs it from user mode. How a call and its test are added: [tests/calls/README](../../tests/calls/README) |
| Checker | *Attention*: a thread that sleeps, one that leaves the kernel, and a poster. It includes the code of `Switch` and `WaitList`. Planted bugs: the bit set after `wait` is loaded; `attention` loaded before `wait` is stored; the bit cleared after the look; `onCpu` loaded first; an interrupted thread that stays on the list, or whose timer stays armed; the store of `onCpu` relaxed; a mask in a word of its own; a sleep lock's wait that is interrupted; a waker that exchanges the bare *waiting*. *A signal to a process with two threads*, one of which ends, blocks it or parks. Planted: nobody passes it on; a thread that parks with a stop on the way and does not take it |
| Kernel | A thread that computes while another posts to it, with random preemption: the delay has a limit. Floating-point registers of 16 programs that switch all the time. A copy from a page that is being unmapped |

## Jobs

| Job | Files | Needs |
|---|---|---|
| Shared 1, before all else in M2 | `core/exec`: `ThreadOwned`, `WaitEnd`, `EndsFor`, `Failure`, `lookAtAttention`'s interface, `UserSide`, `wait(on:)`, `tryShared` and `tryExclusive`, `endCurrentThread`, `Use` and the ender; the list of what a thread holds, the order of sleep locks and its check. `foundation`: `UserRange`, `ControlCode`, `UserInput` and its sisters. The bare types `Credential`, `Limits` and `UserFrame` | |
| Shared 2, after the other three designs' shared jobs | `Caller`, `Contract`, `ProgramFormat`. *Built* | |
| Permission | `services/security/`: `Credential`, `authorize`, `Limits`, capability mode and the rights of descriptors | Shared 1 |
| Entry and exit | `arch/*/trap.S`, `Trap.swift`, `UserFrame`'s rules, `UserRegisters`, `leaveUser` and `enterUser`; copy routines and `UserMemory` without `hold` | Shared 1; the fault's entry point, declared in `address-spaces`' shared job |
| Waits and attention | `core/exec/`: `WaitList`, `Switch`, `ThreadCore`, `SleepLock`, `Attention`, and the models, with the calls of `leaveUser` and `enterUser` in `Switch`. Nobody else changes these files meanwhile | Shared 1 |
| Dispatch | `contract/syscall/`: `Reply`, `SystemCall`, `Enter`, the `switch`, hooks, the log of what is missing | Shared 2, permission, entry and exit |
| The calls | One file for each family, with its call test | Dispatch, and each family's service |

## Left out

- `ptrace`, `ktrace`, audit, jails, MAC: M4, at the points above. With them the `SIGTRAP` for single steps over a call, and the one for refusals in capability mode (`kern.trap_enotcap`, off by default). Whole signals: M4's `signals-and-terminals`. M2 has the signals that `sh` uses.
- **A separate page table while programs run, against Meltdown.** Two of the charter's machines need it, both in M10: Ivy Bridge (Mac Pro 6,1), and Coffee Lake (OptiPlex 3060, Core i3-8100T). The entry code is in a section of its own, and leaves room.
- Old calls from before FreeBSD 14 (charter D4), and 32-bit programs (D3).

## What the owner decided

1. **Charter D3, D4 and D9**, which the roadmap wants settled before M2: no 32-bit programs, old calls back to FreeBSD 14 only, hooks for DTrace at the three points. *Recommended as the charter proposes them.*
2. **The table against Meltdown waits for M10.** Until then a boot on a CPU that needs it prints a warning. *Recommended.*
3. **A call counts as built only with a call test that ran on stock.** *Recommended.* It costs perhaps a third more work for each call, and it is what M2's exit test asks for.

## What the first review changed

Fable found ten errors and eleven gaps. The largest: a signal could be missed by a thread that was just being switched in, because the built code stores `onCpu` without ordering; an interrupted wait could lose its signal, or look for ever; user access stayed open across a switch on amd64 and arm64; `read` into a bad buffer failed where stock's succeeds.

`Caller` no longer holds the `Sleepable` and lives in the thread. The table of what `lookAtAttention` does is new.

**The review of all four together** found that a signal could have ended a thread's wait for a sleep lock, which panics; the mask now stands in the same word as the state. It also found that these jobs could not be done in any order. They are in two parts now.

**The second round** found four errors. With the mask in the word, M1's wakers and timers would never have woken an interruptible wait. ^Z and `fg` would have ended `sigsuspend` and `nanosleep` with `EINTR`. `ioctl` refused requests without data. And `fork`, `execve`, `sigreturn` and exit could not be written, since a call reached neither the registers nor its own references: *the program thread's record* is new.
