# 14 Verification

**Purpose.** Say how we know the kernel is right: that it keeps the contract, that its concurrent code is sound, that it survives failure, and that it is fast enough.

## The oracle

The charter's guarantee is a comparison, so the main test method is a comparison. The **oracle** is the stock FreeBSD kernel: the reference revision's `GENERIC`, built from `../freebsd-src` with its userland, booted in QEMU on each ISA with the same firmware, disks and devices that our kernel gets.

- The oracle is built from source by FreeBSD's own cross-build support on the development host, into a build directory. `../freebsd-src` is never written to.
- The same userland image boots on both kernels. Only `/boot/kernel` differs.
- A test passes when both kernels give the same observable result. Where stock itself varies from run to run, the test states the allowed spread, measured on stock.

### How a script runs on both

`./kb oracle [script] [isa]` runs a script on stock. `./kb compare [script] [isa]` runs it on both kernels and reports the first line that differs. Scripts are in `tests/oracle/`.

1. The stock installation is made into a disk: an EFI system partition with its `loader.efi`, and a UFS root. Our kernel, when it is the one under test, takes the place of `/boot/kernel/kernel`. QEMU keeps writes to the disk apart, so each run starts from the same one.
2. The loader's environment names our script in `init_script`, and `/rescue/sh` in `init_shell`. FreeBSD's `init` then runs it before anything else, with only the root (read-only) and `/dev` mounted. No file of the installation is changed.
3. The script's output goes to the serial console between two marker lines. Kernel messages are switched off meanwhile (`kern.consmute`), where the kernel can do that. What is between the markers, and the script's exit status, is the transcript.
4. A panic, the debugger, a missing root or our kernel's halt ends the run at once, with the console's last lines.

The oracle is stock in source, configuration (`GENERIC`, with its debugging options) and installation. It differs in these ways:

- It is compiled by the host's Clang, not the one in FreeBSD's tree.
- It has no compiler, 32-bit libraries, manual pages or test suite. The test suite is added when a milestone runs it.

The first build of all three ISAs took 32 minutes on the development host (16 threads) and 16 GB of disk. After that, a short script on x86-64 takes about 10 seconds.

A difference has three possible causes: our bug, a deliberate omission (charter), or stock's bug. The third goes into `../freebsd-bugs`, and the test records which behaviour we chose.

## The layers of testing

| Layer | What | Where it runs | When |
|---|---|---|---|
| **Compile probes** | Small programs that pin down what the pinned compiler does ([01](01-types.md)) | Host | On each toolchain change |
| **Build checks** | No reference counting linked; `unsafe` ceilings; layer imports; section placement; header comments | Build | Every build |
| **Host unit tests** | **lib** modules: parsers, formats, state machines, allocators, the scheduler | Host, Swift Testing | Every change that risks them |
| **Model checking** | Concurrent algorithms, through every interleaving | Host | Every change to them |
| **Fuzzing** | Everything that parses bytes from outside | Host | Continuously, with a saved corpus |
| **In-kernel self-tests** | Mechanisms that need the real machine: traps, page tables, context switch, locks | QEMU, three ISAs | Every change that risks them |
| **Differential tests** | The contract, call by call and tool by tool | QEMU, both kernels | Every change that risks them |
| **FreeBSD's own test suite** | `/usr/tests`, run by `kyua` | QEMU, both kernels | At milestone exits, and nightly when it exists |
| **Fault injection** | Allocation failure, device failure, power cuts, random preemption | QEMU | At step exits |
| **Hardware in the loop** | What emulation cannot show: power, heat, real devices | The target boards | From M6 |
| **Performance** | The budgets of charter D12 | The target boards only | From M6, enforced from M7 |

### Test what a change risks

A map from source paths to the tests they risk decides what runs for a change. A new test gets its row in the same change. The full suite on every ISA closes a milestone. A check that flakes is fixed or removed, never retried.

## Differential tests

Four kinds, from narrow to broad:

1. **Call tests.** A small program makes one system call in many ways (good arguments, each bad argument, each boundary) and prints the result and errno. Both kernels must print the same. The cases come from the manual page, from FreeBSD's tests, and from reading the code for the order of checks.
2. **Projection tests.** Dump a `sysctl` subtree, or run `ps`, `netstat`, `ifconfig`, `devinfo`, `gpart show`, `procstat`, on both kernels in the same state, and compare after masking fields that legitimately differ, such as times and addresses. The mask is explicit and reviewed.
3. **Round-trip tests.** One kernel writes a disk, the other reads and checks it, both ways: UFS with `fsck_ffs`, partition tables, `geli` volumes, and ZFS pools when there is a ZFS. The same over a virtual network link: one kernel on each end of a TCP connection under loss and reordering.
4. **Scenario tests.** A script of everyday work: boot to multi-user, log in, start and stop services, create a jail, install a package, build a small program. Compared by transcript.

### FreeBSD's test suite

FreeBSD ships several thousand tests of its own, organised by `kyua`, covering system calls, the network stack, filesystems, `pf`, jails, Capsicum and the tools. They are the largest ready-made statement of the contract that exists.

- The suite runs on the oracle first. That result is the baseline: stock itself fails or skips some tests in QEMU.
- The exit test is equality with the baseline, test by test, not "all pass".
- Tests that poke at kernel internals through interfaces we do not have are listed with the omission they follow from.

## Model checking

Concurrent kernel code fails in interleavings that tests rarely reach. The algorithms that matter are written as **lib** code over a "world" protocol (threads, locks, atomics, the clock), and a checker runs them through every order of their threads for small cases.

- **Subjects:** the gate and ledger of [07](07-lifetimes.md), the vnode life cycle, the island state machine, the reclamation mechanism, wait queues and wake-ups, the zone allocator's per-CPU caches, socket teardown.
- **Planted bugs.** Each model comes with mutations (a dropped barrier, a swapped pair of lines) that the checker must find. A checker that finds nothing is not evidence until it has found these.
- **Weak memory.** Orderings weaker than sequentially consistent are checked under a model that allows the reorderings ARM64 and RISC-V perform, not only x86-64's.

The checker itself is a host tool of ours, in Swift.

## Fault injection

| Fault | Method | Requirement |
|---|---|---|
| Allocation failure | Every allocation fails on a schedule that walks through all call sites ([06](06-memory.md)) | An errno to the caller, nothing leaked, nothing corrupted |
| Random preemption | Threads are switched at random points, including in the kernel | Every test still passes |
| Device stops answering | A QEMU device model, or the driver's register world, goes silent | The ending of [07](07-lifetimes.md) completes; the ledger is empty or names what is held |
| Power cut | QEMU is killed at random points during writes | The filesystem recovers; `fsck` is clean; data that was `fsync`ed is there |
| Malformed input | Fuzzed firmware tables, disk images, packets, ELF files, ioctl arguments | Rejection, never a panic |
| Hostile firmware replies | A peer returns out-of-range values, or nothing | The island becomes `failed` ([04](04-power.md)) |

## Debug builds

A debug kernel carries what FreeBSD's `INVARIANTS` and `WITNESS` kernels carry: assertion of invariants, lock-order checking by rank ([05](05-execution.md)), detection of sleeping where it is forbidden (for what tokens cannot express), redzones and use-after-free poisoning in the allocator, and stack guard checks. The reference kernel's debug options are the comparison for what a debug build should catch.

A kernel debugger on the console, and crash dumps with our own reader (charter D8), are needed from M1. Without them every later failure is a guess.

## Performance

- **Budgets are numbers with a running check.** Each has a target, the milestone that first enforces it, and a benchmark. A budget with no check running is not a budget.
- **Measured on boards, never on a build host or in QEMU.** Compared interleaved with stock on the same board, because sequential runs mostly measure the machine.
- **A regression is fixed or accepted in the open.** A limit is never loosened in the change that would fail it.
- **First benchmarks:** system-call round trip, context switch, page fault, fork and exec, pipe and UNIX-socket throughput, file read and write through the cache, TCP throughput and connection rate, NVMe request rate, a package build. Then idle power, which FreeBSD does not optimise and where we expect to be ahead.

## Hardware in the loop

Each target board has a notebook in the repository: what was measured, what surprised us, what firmware version it ran. A board can be power-cycled and its serial console read by the test harness. Corrections ([03](03-machine-graph.md)) cite the notebook entry that justifies them.

## Open questions

- How large is the QEMU baseline of FreeBSD's suite on each ISA, and how long does it run?
- Fuzzing the system-call surface itself, with a fuzzer that knows FreeBSD's calls. Which tool, and under what licence?
- Continuous integration: where it runs, and which board farm.
- Formal proof beyond model checking, for the few algorithms where it would pay. Not planned; noted.
