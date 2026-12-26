# 16 The Darwin contract

*Draft of 2026-12-25, reviewed and corrected the same day. Nothing here is built. No feature is scheduled before M4, but some [choices come earlier](#what-to-settle-early).*

**Purpose.** Run unmodified third-party 64-bit macOS applications on KaneBSD, on a userland of our own, beside FreeBSD's programs and without weakening their guarantee.

## The goal, and its limits

> A third-party application built for macOS, for x86-64 or arm64, runs on KaneBSD on a machine of the same ISA, if it uses only the libraries and services on our published list.

**Settled by the owner, 2026-12-25:** the target is third-party 64-bit applications. 32-bit applications, for older games, are [undecided](#32-bit-applications).

What follows from it:

- **The contract starts at the libraries, not at the kernel.** An application is linked against `libSystem` and frameworks, by install name and exported symbol. That is the interface which Apple keeps for applications. What lies between Apple's `libSystem` and its kernel is private to Apple.
- **Not a goal: booting Apple's userland.** No file of macOS is needed to run, and none is shipped.
- **Not a goal: kernel extensions, or applications of one ISA on another.**
- **RISC-V has no such contract.** There are no macOS programs for it.

| ISA | What it brings | What is hard |
|---|---|---|
| x86-64 | Most of the older catalogue, on five of the charter's boards. 4 KiB pages, as ours | macOS 28 ends general support for Intel applications, so new ones will become rare |
| arm64 | New applications, for as long as there are Macs | 16 KiB pages, the CPU features of an M1, thread-local storage |

## Why L6 is not replaced

The Darwin contract stands beside FreeBSD's. Each process has one of the two.

- **FreeBSD's contract is how the kernel is tested** ([14](14-verification.md)). Without it there is no oracle for anything below L6.
- **The base system stays FreeBSD's**: `init`, `devd`, the network's configuration, the installation of software.
- **Mach is not a projection.** L6 renders state that exists. Ports and messages are state of their own, which many threads change at once. They are a service, in L5.

```text
        FreeBSD programs                    Darwin programs
              │                    our libSystem, dyld, frameworks
 ═════════════╪═══════════════════════════════╪══════════════════════
 L6   contract/freebsd                contract/darwin
      ELF start, syscalls,            Mach-O start, BSD calls, Mach traps,
      sysctl, devfs                   MIG decoding, comm page, its sysctl
 ─────────────────────────────────────────────────────────────────────
 L5   process · security · vfs · net · accel  +  mach: ports, rights,
                                                 messages, port sets
 ─────────────────────────────────────────────────────────────────────
 L3   memory · execution · power      + what the table below names
```

Rules, beside those of the [architecture](../architecture.md):

1. **Rule 5 becomes: only L6 knows the format of a contract.** Neither contract imports the other.
2. **A process's contract changes only at the commit of `execve`.** Either kind may start the other. Descriptors, credentials, the process tree and signals are shared.
3. **`services/mach` names no Darwin number and no MIG layout.** It has typed ports, rights and messages.
4. **FreeBSD's side pays nothing measurable.** One look at the process's contract for each entry, within charter D12.

## The kernel's side

| Part | What there is | What is missing |
|---|---|---|
| **Start of a program** | `lib/elf`; `ProgramFormat`, planned in [`process-lifecycle`](../lld/process-lifecycle.md) | `lib/macho`: thin and universal files, segments, `LC_MAIN` and the older `LC_UNIXTHREAD`, the dynamic linker. Fuzzed, as the ELF parser |
| **Processes** | Fork, `execve`, signals, `wait` | `posix_spawn` is a system call there. What `ps`, `procstat` and `ptrace` of FreeBSD show of a Darwin process, and the reverse |
| **System calls** | One path, [`syscall-path`](../lld/syscall-path.md) | A second table. On arm64 the number is in `x16`, and Mach traps have negative ones; on x86-64 the class is in the number's high bits |
| **Errors** | `Errno`, with FreeBSD's numbers | A translation at the edge. 1 to 81 agree. After that they do not: `EOVERFLOW` is 84 in both, but `ECANCELED` is 85 here and 89 there, and Darwin's `EOPNOTSUPP` is 102, apart from `ENOTSUP`. We have one value for those two. **Errors also reach programs as data**, as from `SO_ERROR` and in a `kevent`, so each place that encodes one translates it |
| **Signals** | `lib/signals`. 1 to 31 have the same numbers | Darwin's frame, and no signals above 31 |
| **Memory** | Entries, objects, shadows, maximum protection, inheritance: the model has Mach's ancestry | See [Memory](#memory) |
| **Ports and messages** | Nothing | See [Mach](#mach) |
| **Threads** | Threads, lending of priorities | See [Threads](#threads) |
| **Files** | The vnode layer | Lookup that ignores case, chosen for each mount; `getattrlist` and its sisters; clones; extended attributes under Darwin's names |
| **Events** | `kqueue`, from M4 | `EVFILT_MACHPORT`, `EVFILT_WORKLOOP` and the calls `kevent64` and `kevent_qos`. **What FSEvents is built on**: changes anywhere below a folder, for one listener. Brave, Zed, LM Studio and Affinity Photo import it. `inotify` watches one folder at a time |
| **Security** | `authorize`, with places for policies | Answers about code signatures (`csops`). Whether signatures are enforced is open. **A sandbox that a process puts on itself, by rules in Apple's language**: [browsers will not be safe without it](../research/darwin-app-survey.md#what-it-asks-of-the-kernel). Its rules name files by path, and `authorize` sees the file, so it must be able to ask for the path. arm64 programs are always signed, at least by the linker |
| **Devices** | The machine graph | IOKit's registry as one more projection of it, as `devinfo` is. Clients for each driver only where an application needs one |

### Memory

- **Pages of 16 KiB on arm64.** Our frames and page tables have 4 KiB, and that need not change. The contract shows 16 KiB, and every range that it maps, protects or removes is aligned to that. A program then has no operation that could show the smaller page. Two things need care:
  - *the end of a file*: up to the next 16 KiB there are zeros, where a map of 4 KiB pages gives `SIGBUS`. In a shared map they are part of a page that all see, so a write there by one process is read by another. Our object has no such page: `core/mem/Fault.swift` refuses it. Who owns these pages, that FreeBSD's programs do not see them, and what truncation does to them, needs a design;
  - *what a call reports in pages*, such as `mincore` and `task_info`.
- **Copies between processes.** Mach messages carry memory, copied on write. [`address-spaces`](../lld/address-spaces.md#locks) allows two maps to be locked only in fork. So a copy has two steps: the range is taken out of the sender's map into a *detached copy*, a list of objects and offsets that no map has. Later that is entered in the receiver's. One map is locked at a time, and the copy is what a queued message holds.
  - **Fork's copy of an entry does not serve for this.** For shared memory that is inherited as a copy, it makes the parent's own mapping private. A sender would be cut off, silently, from memory that it shares. *Proposed:* private memory is copied on write, and the pages of shared memory are copied when the message is sent. What that costs for large messages is to be measured.
- **Named entries**: a port that stands for a memory object, for shared memory.
- **Purgeable memory** and tags for `vmmap` may come late. An application sees little of them.
- **A layout of its own.** The comm page's address may lie where a FreeBSD program has its stack or its shared page. `MapLayout` belongs to each map, so the contract supplies it.
- **The comm page** is at an address fixed by the ISA, and holds the time and the CPU's features. If only our own `libSystem` reads it, its content is ours to choose. Which applications read it themselves is to be measured.

### Mach

`services/mach` is the largest new part. It needs a low-level design before any code (I, C).

- **A port** has one receive right, and counted send and send-once rights. Each task has a table of names for the rights it holds.
- **A message in a queue holds rights, memory and descriptors' stand-ins.** They are owned values, so a message that is destroyed gives them back.
- **Cycles.** A receive right may travel in a message to a port whose own right travels the other way. Nothing would ever free the two. M4's `sockets` has the same problem with descriptors sent over UNIX sockets, and **the two should have one answer.**
- **A port's end** is an ending as in [07](07-lifetimes.md): senders are told, waiters wake, the queue is destroyed without recursion.
- **Tasks and threads as ports.** Holding a task's port is authority over that process. It is granted by `authorize`, as `ptrace` is.
- **Exceptions**: a fault becomes a message, and the thread waits for the reply. Crash reporters in applications use this.
- **Priority** passes through a message to the thread that will answer it, by `core/exec`'s lending.

### Threads

- **Thread-local storage.** On x86-64 it is found through `gs`, which each thread has already. On arm64 it is found through `TPIDRRO_EL0`, which `arch/include/user.h` sets to zero. That becomes a word of each thread.
- **`ulock` and `psynch`**: the waits below locks and condition variables. If `libpthread` is ours, they may be built on `umtx`'s queues, and need not be Darwin's calls. `__ulock_wait` and `__ulock_wake` are exported all the same, because [Brave](../research/darwin-app-survey.md#what-it-asks-of-the-kernel) calls them itself. Ghostty and LM Studio import `__ulock_wait2` too.
- **Work queues.** libdispatch wants the kernel to add a thread when one of its own blocks, and to hold one back when enough run. `core/exec` must tell L5 when a program's thread blocks and wakes. libdispatch also has a way without this, by its own pool of threads. **Begin with that, and measure.**
- **Quality of service** classes become priorities, and later a preference for a CPU class ([05](05-execution.md)).

### CPU features on arm64

Apple's compiler builds for the M1 by default: ARMv8.5 without some parts, among them `lse`, `dotprod`, `fullfp16`, `jsconv`, `flagm`, `rcpc` and `sha3`. A program does not ask before it uses them. So a board can run arm64 applications only if all its CPUs have these. The Orange Pi 6 Plus is expected to. The Dragon Q8B is older, and **must be checked before it is promised.** If one is missing, the kernel could emulate it at the trap for an unknown instruction, slowly, or the board has no arm64 applications.

Applications are `arm64`, without pointer authentication in their interface. `arm64e` is Apple's own programs', and is not needed.

### Where Darwin's files are

Both userlands want `/usr/lib`, `/etc`, `/tmp` and `/var`, with different content. An application has such paths built in. To settle before X1:

- Darwin processes have a root of their own, or see one tree laid over the other. `Directories` has a root for each process already.
- What is shared: at least home directories, temporary files and devices.
- What a path means that a FreeBSD program passes to a Darwin one, as an argument or in the environment, and what `execve` of the other kind does with the root.

## The userland's side

This is the larger half, and is a project of its own, in a tree of its own.

| Layer | Source |
|---|---|
| dyld, `libSystem` (C library, threads, dispatch, blocks), the Objective-C runtime | Apple publishes much of this. A mixture of that and our own, above our own lowest library |
| The C++ and Swift runtimes | LLVM's and Swift's, open source |
| launchd, XPC, notifications, preferences | Ours, by observed behaviour. XPC's library is not published |
| Foundation, CoreFoundation | Swift's open-source versions are a start. The Objective-C side is not in them |
| CoreGraphics, CoreText, CoreAnimation, AppKit | Ours. AppKit, CoreGraphics and the text engine begin with [Otorongo's](17-desktop.md#one-appkit-built-twice), in Swift |
| OpenGL, Metal | Mesa for the first, with its compatibility profile. Metal needs its library, and a compiler both for its shaders' source and for the compiled `metallib` format, above Vulkan |
| CoreAudio, GameController, IOKit's library | Ours, for what games need |

- **What to build is counted, not guessed.** A tool reads the imports of a chosen set of applications, and gives the list of symbols by library and by how many need each. It is [13](13-contract.md#measure-first)'s rule, applied to libraries. [Six games](../research/darwin-app-survey.md) import 2,184 symbols together on x86-64. On arm64, three games, a browser and five other applications import 7,967, a quarter of them for one program made with SwiftUI.
- **No silent stubs** here either. A missing symbol fails with its name.
- **Some applications go below the libraries**, with system calls of their own: Go's older programs, copy protection, anti-cheat. So XNU's public call numbers are kept where we have the call. The rest is refused and logged.

## 32-bit applications

*Undecided.* Nothing in this design depends on it. What is known:

- They are i386 programs. The last macOS to run them was 10.14. Today's SDK has no i386 libraries at all.
- **They need a second set of libraries**, whatever the kernel does: other structure layouts, the older Objective-C runtime, and Carbon and QuickTime for the oldest games. That is the real cost.

| Way | Kernel | Judgement |
|---|---|---|
| **A. A full 32-bit contract**: i386 calls, 32-bit frames, 32-bit libraries down to the bottom | Reopens charter D3 for a second contract | The most work, in the place where it costs most |
| **B. A 64-bit process that runs 32-bit code**, and changes to 64-bit libraries at the framework's edge. Wine does this for Windows programs | Small: a 32-bit code segment for a program, and signals and faults that arrive while it is in use. D3 stands, as no 32-bit *process* exists | **Preferred, if it is done.** x86-64 only |
| **C. An emulator of i386 in the same place** | None | Slower, and works on arm64 too. Old games may allow it |

B and C share their upper half, so choosing between them can wait. **To keep the way open costs only this:** a Darwin process can leave its low 4 GiB free, and `AMD64UserRules.accepts` stays the one place that decides which code segments a program may have.

*Recommended:* decide after X3, from a list of the games wanted and what each one imports.

## What to settle early

| When | What |
|---|---|
| **Now** | The rest of X0. [The first five games](../research/darwin-app-survey.md) need AppKit, and OpenGL before Metal. [Brave](../research/darwin-app-survey.md#brave) needs a sandbox, and Mach whole. 32-bit programs are still open |
| **M2** | The three choices below |
| **M3** | Lookup that ignores case, before the name cache is designed in `reclamation`: a cached "not there" for `Foo` must go when `foo` is created. **A file's path, found from the file**, in the same cache: FreeBSD's own tools ask for it, and a sandbox's rules need it. What it answers for a file with several names, or none, is part of the design |
| **M4** | One answer to cycles, for `sockets` and for ports. Room in `kqueue` for a source that is a port. `inotify` and changes below a whole folder, designed together: one place in the file layer reports a change, and both listen there |

### M2

The dispatcher, `Caller` and `ProgramFormat` are not written yet. Three small choices keep this design possible. None adds a feature, and FreeBSD's is the only contract until X1. They are in the two low-level designs.

| # | Change | Where |
|---|---|---|
| 1 | A process has a `contract`: an enum with one case, set at `execve`'s commit and copied by fork | [`process-lifecycle`](../lld/process-lifecycle.md#the-contract-of-a-process) |
| 2 | `ProgramFormat` is chosen by it, and covers the entry of a system call and the report of a refused fault, beside the program's start and the signal frame. `setSystemCallEntry` takes one entry for each boot, so that is a function of L5, which chooses | The same, and [`syscall-path`](../lld/syscall-path.md) |
| 3 | An `Errno` stays typed until L6 encodes it, in a result or in data. L5 never gives a program a raw one. (`Mount.swift` keeps one for itself, which is fine) | `syscall-path` |

If any of them makes M2 slower or harder to read, leave it out: each can be added later at a cost that is known.

## Stages

A track of its own, **X**. Each stage names what it needs of the [roadmap](../roadmap.md).

| # | Work | Needs | Low-level design | Exit test |
|---|---|---|---|---|
| X0 | Count imports of a chosen set of applications. Record how they behave on macOS | — | — | The lists are checked in. *Begun: [five games and a browser](../research/darwin-app-survey.md)* |
| X1 | Mach-O, the second table of calls, pages of 16 KiB, dyld, the base of `libSystem` | M4 | `contract-selection` (I) | Command-line programs, unmodified, on both ISAs, give macOS's output |
| X2 | Ports, messages, detached copies, exceptions; libdispatch, Objective-C, Swift | X1 | `mach-ipc` (I, C) | Threaded programs run. The checker finds every planted bug in the models of ports |
| X3 | launchd, XPC, CoreFoundation and Foundation | X2, M5 | — | A chosen set of tools and services runs |
| X4 | Windows, drawing, input, sound; AppKit | X3, G2 | To be planned | `DOSBox -version` runs, then a small application, unmodified, is usable. Brave without a window opens a page from the disk |
| X5 | OpenGL | X4, G4 or G5 | To be planned | Pool of Radiance and Baldur's Gate: Enhanced Edition are playable |
| X6 | Metal | X5 | To be planned | Return to Monkey Island is playable |

X0 can be done at any time, and corrects all that follows.

**The owner decides twice whether to go on:** after X0, when the size of the userland is counted, and after X1, when the cost of the kernel's side is known. The userland is the larger half by far.

**The oracle is macOS on a Mac**, as stock FreeBSD is elsewhere: one program, run on both, and the transcripts compared. A Mac with Apple silicon covers arm64, and x86-64 through Rosetta up to macOS 27. An Intel Mac covers x86-64 for longer.

## Licences

Proposed rules, for the owner to settle, with legal advice before anything is released:

1. **XNU's source is not read by those who write the kernel.** It is under the APSL, whose terms cover files derived from it. The kernel's sources are the SDK's public headers for facts of the interface, CMU's Mach under its permissive terms, published books and papers, and what programs observe.
   - **Some of the interfaces above are, as far as we know, not in the public SDK**: `ulock`, `psynch`, `EVFILT_WORKLOOP` and `kevent_qos`. `ulock` now has one for two of its calls: LLVM's libc++ declares `__ulock_wait` and `__ulock_wake`, and not `__ulock_wait2`, which still needs one. Each of the others needs a source by name before it is built: published code under another licence, or a specification written behind a wall, as in `../chinese-wall`. Without one it is left out, and our own libraries do without it.
2. **APSL files stay in the userland's tree**, unmixed with BSD-licensed files, as CDDL ones do under the charter.
3. **Nothing of Apple's is redistributed**: no library, framework, font, or header from the SDK. Declarations are written by us.
4. **GPL implementations of the same thing are not read**, as everywhere. That is to be checked file by file for each project that looks useful.

## If this is accepted

| Document | Change |
|---|---|
| [Charter](../charter.md) | A decision, D16: the Darwin contract as a second one, after the first holds. The licence rules above. D3's row says that it is about FreeBSD's programs |
| [Architecture](../architecture.md) | The cake, rule 5, and `contract/` in the source layout |
| [Roadmap](../roadmap.md) | Track X |
| [13](13-contract.md) | Its open question about contracts of a second kind points here |
| [14](14-verification.md) | The second oracle |

## Open questions

- Which applications and games are the target set? [Five games and a browser are surveyed](../research/darwin-app-survey.md). Cyberpunk 2077 and Baldur's Gate 3 are wanted too, and so are ordinary applications: Brave is the first, and more are to be chosen.
- Is a file system that ignores case a property of the mount, or of a directory? Many applications expect it without knowing.
- Are code signatures checked, or only reported as valid? A false report is a silent stub, by [13](13-contract.md#stubs)'s own rule. Two of the five surveyed games have signatures that do not hold, so a broken one cannot be a reason to refuse a program.
- Which copy-protection schemes do the wanted games have? Some will not run here, whatever we build.
- How do FreeBSD's programs and Darwin's share one desktop: one compositor, one clipboard, one set of fonts?
- Is the userland a repository of its own from the start?
