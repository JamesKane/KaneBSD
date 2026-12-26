# Roadmap

*Draft of 2026-12-24, brought up to date on 2026-12-26.* What is built, in what order, and where a low-level design (LLD) is worth writing before the code. This is the only place milestones are listed.

**Now: M2. M0 and M1 are done: their exit tests passed on 2026-12-24 on all three ISAs, in QEMU. Of M2, programs, files, processes, signals and `execve` are there, and stock's own `/rescue/sh` starts. Next is what `init` and `sh` need besides, and then the exit test.**

## How to read this

- A milestone is done when its **exit test** passes on every ISA it names, not when the code is written.
- Only the next milestone has ordered steps. Later ones list areas of work, and get steps when they are close.
- Sizes (S, M, L, XL) are relative guesses, not dates.
- A step that measures comes before the step it informs. If the measurement contradicts this file, this file changes first.
- Up to M5 everything runs in QEMU. No board is touched until FreeBSD's userland and network work there.

## Low-level designs

The high-level designs (HLDs) in [`design/`](design/) say what each part is and why. An LLD says how one part works, closely enough to code from. It is written **just in time**: when its milestone is current, and its measurements and experiments are in, not before.

**Write one when at least one of these holds:**

| | Reason | Typical sign |
|---|---|---|
| **I** | Many modules will be written against the **interface** | Changing it later means touching every driver or filesystem |
| **C** | **Concurrency** that tests will not reach | Several locks, lock-free reads, a teardown race. Comes with a model for the checker |
| **D** | A mistake loses **data** or damages hardware | On-disk ordering, power sequences |
| **P** | A **port** whose shape must change | FreeBSD's algorithm is kept and its ownership or structure is not |

**Do not write one** when a public specification or FreeBSD's source already is the design (virtio, NVMe, FAT, UDP), when the HLD is enough to code from, or when an experiment would answer the question sooner.

**An LLD contains:** the types and their states; the interface; ownership and lock order; what happens on each failure; what is measured or compared; and what it leaves out. Aim for a few pages. It lives in `docs/lld/<name>.md`, is reviewed by the owner before the code starts, and is corrected in the same change when the code proves it wrong. Where it disagrees with an HLD, the HLD is fixed too.

In the tables below, **✎** marks an LLD to write first, with its reason. **—** means go straight to code. **⚗** marks an experiment that must finish before the LLD, or instead of one.

## Overview

```mermaid
flowchart LR
  M0["M0 Foundations"] --> M1["M1 Core kernel"] --> M2["M2 First program"] --> M3["M3 Disks and files"] --> M4["M4 Multi-user"] --> M5["M5 Network"] --> M6["M6 First metal"] --> M7["M7 Power proof"] --> M8["M8 Heterogeneous proof"]
  M6 --> M9["M9 RISC-V metal"]
  M7 --> M10["M10 Remaining boards"]
  M10 --> M11["M11 Development machine"]
  C --> M11
  M5 --> C["C: contract breadth"]
  M5 --> G1["G1-G2: graphics in QEMU"]
  M6 --> G3["G3: Sky1 display"]
  G1 --> G3 --> G4["G4: Mali"] --> M8
  M5 --> H["H: input and sound"]
  G1 --> U4["U4: our desktop"]
  M4 --> U4
  H --> U4
  M7 --> G4
  M4 --> K["K: modules"]
  M3 --> Z["Z: ZFS"]
```

| # | Milestone | Size | Exit test | LLDs |
|---|---|---|---|---|
| **M0** | [Foundations](#m0-foundations) | M | An empty kernel, started by stock `loader.efi`, prints a line on three ISAs. The oracle boots under the same harness | 2 |
| **M1** | [Core kernel](#m1-core-kernel) | L | 4 CPUs run kernel threads under preemption, and self-tests pass, on three ISAs | 4 |
| **M2** | [First program](#m2-first-program) | L | FreeBSD's static `/rescue/sh` runs a script with the oracle's output | 4 |
| **M3** | [Disks and files](#m3-disks-and-files) | XL | A UFS root survives power cuts, and disks pass between both kernels | 6 |
| **M4** | [Multi-user](#m4-multi-user) | XL | An unmodified installation boots to a login, and its tools agree with the oracle's | 6 |
| **M5** | [Network](#m5-network) | XL | The same installation configures its network and installs a package | 3 |
| **M6** | [First metal](#m6-first-metal) | XL | It boots from NVMe with networking on the Orange Pi 6 Plus and the X870E | 4 |
| **M7** | [Power proof](#m7-power-proof) | L | On Sky1 every idle island is off, and idle power is compared with stock | 2 |
| **M8** | [Heterogeneous proof](#m8-heterogeneous-proof) | L | Decode → GPU → display on Sky1 with no copy, under one heat budget | 1 |
| **M9** | [RISC-V metal](#m9-risc-v-metal) | L | It boots on the Orange Pi RV2, then the BPI-SM10 | 1 |
| **M10** | [Remaining boards](#m10-remaining-boards) | XL | OptiPlex 3060, Z690 build server, Dragon Q8B, VisionFive 2, Mac Pro 6,1 | 1 |
| **M11** | [Development machine](#m11-development-machine) | M | The B650E desktop with the RTX 5070 Ti does a day's work on this project | 0 |

| Track | Runs | Delivers |
|---|---|---|
| [**C** Contract breadth](#track-c-contract-breadth) | After M5 | The charter's guarantee: `GENERIC` minus the published list |
| [**G** Graphics](#track-g-graphics) | G1–G2 after M5; G3 after M6; G4 after M7 | The native DRM core and drivers |
| [**H** Input and sound](#track-h-input-and-sound) | H1 with G1; the rest after M6's USB | Keyboards, pointers, controllers and sound, by FreeBSD's interfaces |
| [**K** Modules](#track-k-modules) | K1 any time after M1; K2 after M4 | Native loadable modules |
| [**Z** ZFS](#track-z-zfs) | Z0 any time; Z1 after M3 | A decision, then an implementation |
| [**U** The desktop](#track-u-the-desktop) | U0 to U3 any time, on stock FreeBSD; U4 after G2 and H1 | One desktop for FreeBSD's userland and for Mac programs |

## Decisions due

D1 to D5, D8 to D11 and D13 are settled. The charter's other decisions are proposed, and each has a latest point at which it can stay open:

| Before | Settle | Because |
|---|---|---|
| M3 starts | D6, its first half: UFS first | The second half, ZFS, is Z0's to settle |
| M6 starts | D7 own ACPI interpreter, D12 performance bar | First need for bytecode, and first valid measurements |
| G1 starts | D14 graphics drivers | |
| G7 starts | D15 NVIDIA | |

## M0: Foundations

**Goal.** A complete engineering loop around an empty kernel, and the measurements the later milestones are planned from.

| Step | Work | LLD first? |
|---|---|---|
| 1 | **Toolchain and build.** *Done, 2026-12-24.* The pinned Swift, CMake and Ninja trees for three ISAs, the front-door command, the compile probes of the idiom guide re-run with our flags, and a check that refuses typed-throws closures passed to `rethrows` functions ([01](design/01-types.md)) | — |
| 2 | ⚗ **Loader experiment.** *Done, 2026-12-24: `loader.efi` starts our image on all three ISAs in QEMU, so D2 stands.* The smallest image it accepts, printing one line. The load address, ELF form, CPU state and registers at entry are in [02](design/02-arch-boot.md#what-the-loader-accepts) | — The experiment was the answer |
| 3 | **Oracle and harness.** *Done, 2026-12-24: `./kb oracle` and `./kb compare`. Stock runs `/rescue/sh` on all three ISAs.* Build stock FreeBSD for three ISAs. Boot either kernel with the same firmware, disks and script, and compare transcripts | — [14](design/14-verification.md) is enough |
| 4 | **Measure the contract.** *Done, 2026-12-24: `./kb measure`, and the lists in [`contract/`](contract/README.md).* Trace the oracle from boot to installing a package: system calls, `sysctl` names, `ioctl` numbers, device nodes. Check the lists in | — A tool and its output. They corrected M4 and M5 below |
| 5 | **ABI module and generators.** *Done, 2026-12-24: `./kb abi`, and [`contract/abi`](lld/abi-import.md).* FreeBSD's headers imported unchanged, layouts pinned, `ioctl` constants and the syscall table generated | ✎ [**`abi-import`**](lld/abi-import.md) (I). ⚗ first: which headers the C importer accepts, and what unions, bit-fields and trailing arrays turn into |
| 6 | **Foundation types.** *Done, 2026-12-24: [`foundation/`](lld/foundation.md).* Locks that own their value, context tokens, counted references, method tables, `Errno`, text output, addresses, flags | ✎ [**`foundation`**](lld/foundation.md) (I). Everything is written against these. ⚗ first: each shape compiled at `-Onone` and `-Osize`, and its code read |
| 7 | **Build checks.** *Done, 2026-12-24: the table in [01](design/01-types.md#build-checks).* No reference counting linked, `unsafe` ceilings, layer imports, C header comments | — [01](design/01-types.md) lists them |

**Exit test.** On three ISAs, `loader.efi` starts our kernel in QEMU and it prints its parsed boot metadata. The oracle runs `/rescue/sh` under the same harness. Planting a class, an `unsafe` in a zero-ceiling module and an upward import each fail the build. *Passed, 2026-12-24.*

## M1: Core kernel

**Goal.** L1 and L3 without devices or programs: memory, threads, time, and the means to debug what follows.

| Work | LLD first? |
|---|---|
| Entry, traps, per-CPU data, the kernel's address-space map on each ISA | ✎ **[`kernel-layout`](lld/kernel-layout.md)**, accepted (I). One table per ISA. Assembly, the walker and the dump reader must agree on it. Needs M0 step 2 |
| Frame allocator, page tables, TLB shoot-down, kernel zones | ✎ **[`kernel-memory`](lld/kernel-memory.md)**, accepted (I, C). Frame record, per-CPU caches, who may wait for a shoot-down and with what held |
| Threads, context switch, preemption, wait queues, priority lending, lock ranks, starting CPUs | ✎ **[`threads`](lld/threads.md)**, accepted (I, C). The wake-up and exit races, and the first rows of the lock-order table |
| Machine graph from ACPI's fixed tables or a devicetree. No bytecode yet | ✎ **[`machine-graph`](lld/machine-graph.md)**, accepted (I). The node and edge tables, and what "started" means. QEMU's devices only, but in the shape boards need |
| Interrupt controllers, timers, clocks. The boot test that a spin lock turns interrupts on again, on amd64 and arm64 too | — Public specifications, and FreeBSD's drivers |
| Console, panic, kernel debugger, crash dump and its reader. With panic, turn Swift's stack check back on (`cmake/toolchain.cmake`) | — Plain work. Do it first: everything after depends on it |
| Model checker | — *Built, 2026-12-24*, in `check/`, from the one in VectraOS. `threads` needs three things more of it: threads that move between CPUs, preemption, and waiting for an interrupt |
| Scheduler: one simple policy, behind the interface | — Fairness and CPU classes wait for real hardware (M6) |

**Steps.** What stands on one line can be done side by side.

| Step | Work | Done |
|---|---|---|
| 1 | Console and panic; the model checker | 2026-12-24 |
| 2 | The four low-level designs, reviewed one by one and together | 2026-12-24 |
| 3 | The shared interfaces, as code that compiles and is tested | 2026-12-24 |
| 4 | Entry, traps, per-CPU data and context switch, on each ISA; the machine graph; the checker's three additions | 2026-12-24 |
| 5 | Frames and zones; page tables and shoot-down; controllers, timers and clocks; debugger, dump and its reader | 2026-12-24 |
| 6 | Threads and wait lists; locks that sleep; scheduler and timers; starting CPUs | 2026-12-24 |
| 7 | The models of `threads` and `kernel-memory`, written by whoever did not write that code | 2026-12-24. They found one bug: a change of priority hid a ready thread from an idle CPU. The larger models of `threads` are bounded to one or two preemptions |
| 8 | The exit test | 2026-12-24: `./kb test` |

**Exit test.** Self-tests for memory, threads, locks and timers pass on three ISAs with 4 CPUs, also with random preemption and with allocations failing on a schedule. The checker finds every planted bug in the models of `threads` and `kernel-memory`.

## M2: First program

**Goal.** An unmodified FreeBSD binary runs.

| Work | LLD first? |
|---|---|
| System call path: decode, typed requests, authorisation point, encode, tracing hooks | ✎ **[`syscall-path`](lld/syscall-path.md)**, accepted (I). Every call is written to this pattern. Work one simple call, one with structures and one with an `ioctl` through it on paper |
| Address spaces: map, objects, faults, copy-on-write, `mmap` | ✎ **[`address-spaces`](lld/address-spaces.md)**, accepted (C, P). FreeBSD's shadow chains with our ownership. Fault against unmap, and fork against fault |
| Processes: fork, exec, exit, wait, the process tree and its locks | ✎ **[`process-lifecycle`](lld/process-lifecycle.md)**, accepted (C). Who frees what, and when, between exit, wait and a debugger |
| Vnode layer, path lookup, descriptors, mounts | ✎ **[`vnode-layer`](lld/vnode-layer.md)**, accepted (I, C). Every filesystem is written against it, and its reclaim races are the hard part of VFS. Read UFS's use of it first, so M3 does not change it |
| `devfs`, `tmpfs`, the root unpacked from a file the loader preloads | — |
| ELF loading, auxiliary vector, shared page, user copy | — FreeBSD's headers and source fix all of it |
| Basic signals and a console terminal | — Only what `sh` needs. The full design is M4's |
| What `/rescue/init` and `sh` need besides: `kenv`, a dozen `sysctl` names, clocks and `nanosleep`, random numbers, `reboot` with power off | — Small, each with its call test |

**Steps.** What stands on one line can be done side by side. The jobs are those of the four designs.

| Step | Work | Done |
|---|---|---|
| 1 | The four low-level designs, reviewed one by one and together | 2026-12-24 |
| 2 | `syscall-path`'s *shared 1*. Then the shared types of `address-spaces`, `vnode-layer` and `process-lifecycle`, in this order. Then its *shared 2*. `arch`'s part of `address-spaces` | 2026-12-25 |
| 3 | Entry, exit and user copy; waits and attention; the map; objects; page tables of programs; the core of signals; permission; life of vnodes and mounts; the test filesystem; **the call tests' program, first run on stock** | 2026-12-25 |
| 4 | Faults and fork of memory; the process tree; threads of a program; walking and changing; files and descriptors; dispatch; the ELF parser; the archive reader | 2026-12-25 |
| 5 | `tmpfs` and the root; `devfs` and the terminal; fork and exit; delivery of signals; `execve` | 2026-12-26 |
| 6 | The calls, family by family, each with its call test; what `init` needs besides | Files, descriptors, processes, signals, threads and memory: 2026-12-26. Open: clocks, `sysctl`, `kenv`, random numbers, `reboot`, process 1 |
| 7 | The models, by whoever did not write that code. Each begins as soon as its code is there | Those of attention, objects, faults, vnodes, the tree, signals, gathering, fork, exit and `execve` are there. Open: `address-spaces` by another hand, and a check of each design's list against what is there |
| 8 | The exit test | |

**Exit test.** `/rescue/sh` runs a fixed script and a typed session on both kernels, on three ISAs with 4 CPUs, and the transcripts match. A call test for each implemented system call agrees with the oracle.

## M3: Disks and files

**Goal.** The first drivers, under leases, and a filesystem that can be trusted.

| Work | LLD first? |
|---|---|
| Leases, the gate, the ledger, the ending order | ✎ **`leases`** (I, C). Written and model-checked **before the first driver**, as every driver is shaped by it |
| Memory views, DMA mappings, bounce buffers, quarantine | ✎ **`device-memory`** (I, D). The driver's side of it. IOMMU back ends come at M6 |
| PCI, MSI, the driver interface, virtio block and entropy | — The specifications, and the two LLDs above |
| Storage graph: requests, tasting, topology changes, GPT, labels, memory disks | ✎ **`storage-graph`** (I, C). Orphan and spoil, presented as FreeBSD's tools expect |
| Page cache, read-ahead, write-back, `fsync`, write errors, the page daemon | ✎ **`page-cache`** (C, D). Every filesystem sits on it. Decide here what `sendfile` and a native ZFS will need |
| Lock-free reads and deferred freeing; the name cache as first user | ✎ **`reclamation`** (I, C). M5's network stack is the second user, so design for both |
| UFS: format, allocation, directories, soft updates, journal | ✎ **`ufs`** (D, P). Mostly how soft updates' dependency tracking is held without shared ownership. The algorithms stay FreeBSD's |
| `msdosfs` | — |

**Exit test.** Root on UFS on a virtio disk, on three ISAs. A disk written by either kernel passes `fsck_ffs` and mounts on the other. The same holds after power is cut at random points, and data that was `fsync`ed is there. Unbinding the disk under load ends with an empty ledger. The format parsers survive fuzzing.

## M4: Multi-user

**Goal.** A stock FreeBSD installation boots to a login prompt. The largest milestone by count of calls, corrected from M0's [lists](contract/README.md).

| Work | LLD first? |
|---|---|
| Signals in full, sessions, job control, terminals, pseudo-terminals | ✎ **`signals-and-terminals`** (C, P). One document, because job control ties them. The case table is recorded from the oracle first |
| `kqueue`, `poll`, `select` | ✎ **`kqueue`** (I, C). Every object in the kernel is a source. Registration against closing is a well-known source of bugs |
| `inotify`, and changes anywhere below a folder | — A part of the `kqueue` document: both are queues of events, with registration racing against an object's end. One place in the file layer reports a change. The desktop's folder windows need the first ([17](design/17-desktop.md#seeing-changes)), and Mac programs the second ([16](design/16-darwin-contract.md#what-to-settle-early)) |
| `umtx` and threads, for `libthr` | ✎ **`umtx`** (C). Lost wake-ups, robust mutexes, priority inheritance. Small. Booting starts no second thread, so this can come after the first login |
| `sysctl` tree, the `kinfo_*` structures, `dev.*` | ✎ **`sysctl-projection`** (I). How a service exposes state, how rows are filtered by visibility, stable stand-ins for kernel pointers |
| Credentials, privileges, Capsicum, visibility | ✎ **`authorization`** (I). The one `authorize` call and typed descriptor rights. Jails, MAC and audit plug in here later (track C), so leave their places |
| Socket layer and UNIX-domain sockets | ✎ **`sockets`** (I, C). Buffers, wake-ups, descriptor passing and its cycles. Settle the shape TCP needs |
| Dynamic linking, `rc`, `getty`, `devd` events, resource limits, process descriptors (`pdfork`), `exterrctl`, `kenv` | — Many small pieces, each compared with the oracle |
| What boot asks of the network: an instance with a loopback interface, addresses and routes set through netlink and `ioctl`, UDP to itself | — No LLD yet. `ifconfig`, `route` and `syslogd` use them before the login prompt. The smallest version that is honest: M5's `interfaces-and-routes` replaces its inside |
| `kldload`, `kldstat`, `kldfind`, `modfind` for drivers that are built in | — `devmatch` loads modules during boot. Ours answers that a built-in one is already there, and refuses the rest. Loading is track K |
| System V and POSIX IPC, `ptrace`, `ktrace` | — Nothing from boot to a package uses them. They are here for the exit test's part of `/usr/tests`, so they come last |

**Exit test.** An unmodified FreeBSD image boots from UFS to multi-user on three ISAs. A test logs in, and `ps`, `top`, `procstat`, `mount`, `gpart show`, `devinfo` and `sysctl` agree with the oracle after masking. The chosen parts of `/usr/tests` (`kern`, `sys`, `fs`, `file`, `kqueue`, `vm`, `capsicum`) equal the oracle's baseline. After a clean shutdown `fsck` finds nothing.

## M5: Network

**Goal.** The installation is on a network, and can install software.

| Work | LLD first? |
|---|---|
| Owned packets, external and unmapped storage, offload state | ✎ **`packets`** (I, P). Every protocol and network driver uses it. ⚗ first: port part of TCP's input path on it, and compare the generated code with C's |
| Interfaces, addresses, routes, neighbours; routing sockets and netlink as two renderings of one event. M4's loopback and netlink are its first users | ✎ **`interfaces-and-routes`** (I, C). An interface leaving while packets are in flight. Every stack is an instance from the start |
| TCP | ✎ **`tcp`** (C, P). How closely to follow the source, connection states and teardown, timers, lock scope |
| IPv4, IPv6, ICMP, neighbour discovery, UDP, virtio network, BPF | — RFCs, and FreeBSD's source |

**Exit test.** On three ISAs the installation configures its interface with `dhclient`, and `pkg` installs a package from a mirror on the host. TCP between the two kernels survives loss and reordering in both directions. The `netinet`, `netinet6` and `net` tests equal the oracle's baseline.

## M6: First metal

**Goal.** The same installation on two real machines. The first valid performance numbers.

The Orange Pi 6 Plus comes first, then the X870E. The board's facts are gathered before its drivers are written, in a notebook for each board.

| Work | LLD first? |
|---|---|
| ACPI bytecode interpreter | ✎ **`aml`** (D). Evaluation, locks and the hardware operations it may perform. ⚗ first: which opcodes and methods the two boards' tables use |
| IOMMU: SMMUv3, AMD-Vi, then VT-d; interrupt remapping | ✎ **`iommu`** (I, C, D). Domains per lease, invalidation against unmap, regions firmware reserves |
| USB: xHCI, hubs, keyboards, storage | ✎ **`usb`** (I, C). Transfer ownership and surprise removal. The device-side interface for `libusb` can wait |
| CPU classes and the fairness policy | ✎ **`scheduler`** (C, P). Written against measurements of the oracle: fairness on the X870E, big and small cores on Sky1 |
| NVMe, Ethernet, SD, UARTs, GPIO, I²C, a minimal SCMI peer | — FreeBSD's drivers, specifications, and the board specs |
| Benchmarks and budgets | — [14](design/14-verification.md). Every gap is published from here on. Three are owed from M1: how fair spin locks are and what handing a sleep lock to its best waiter costs ([`foundation`](lld/foundation.md), [`threads`](lld/threads.md)), and what masking interrupts during an allocation costs ([`kernel-memory`](lld/kernel-memory.md)) |

**Exit test.** Both machines boot the installation from NVMe, with networking and a USB keyboard, and run M4's and M5's tests. A day of package building causes no panic. The first comparison with stock is published. On the Orange Pi 6 Plus, that needs a stock FreeBSD that runs there. If none does, say so and record without comparing.

## M7: Power proof

**Goal.** The claim this project exists to make: idle hardware is off, and nothing forgets to turn it on.

| Work | LLD first? |
|---|---|
| Islands, recipes, holds, idle timers, failure and rollback, on Sky1's SCMI domains, clocks and resets | ✎ **`islands`** (I, C, D). Locking along dependency chains, a hold taken while the island is falling, the cost on a hot path. Written with Sky1's real topology on the table |
| Performance domains, sensors, thermal groups, fans, the split of a heat budget | ✎ **`thermal-budget`** (D). The control loop, its limits, and the critical path that depends on nothing else |
| CPU idle states and frequency; `powerd` and `sysctl` views | — Unless measurement shows CPU idle cannot afford to be an island. Then it joins `islands` |

Drivers from M3 to M6 already take registers through a powered handle, with islands that are always on. That is what lets this milestone change no driver's interface.

**Exit test.** On the Orange Pi 6 Plus every island without work is off, engines without a driver included, and each returns on demand. A step that fails leaves a named, recoverable state. A synthetic load on several engines or clusters stays under the thermal limit. Idle power is measured beside stock. The performance bar (charter D12) is enforced from here.

## M8: Heterogeneous proof

**Goal.** Different engines share memory, time and heat. Needs G4.

| Work | LLD first? |
|---|---|
| What programs see for video codecs, and later NPUs | ✎ **`media-interface`** (I). A new user interface is a promise. Survey what FreeBSD's media ports can already speak |
| The Sky1 video codec; fences between three engines; one budget across them | — [09](design/09-accelerators.md), `drm-buffers`, `thermal-budget` and the board spec |

**Exit test.** On the Orange Pi 6 Plus a video is decoded, composited by the GPU and displayed with no CPU copy. Under a lowered heat limit the budget is split by demand, and the frame rate degrades without stalling. Unbinding any one engine mid-stream ends cleanly.

## M9: RISC-V metal

| Work | LLD first? |
|---|---|
| Devices with no IOMMU, partly without coherence | ✎ **`devices-without-iommu`** (D). When a quarantined frame may return if the device cannot be reset. An amendment to `device-memory` may be enough |
| Clocks, resets, pins, storage and Ethernet for the SpacemiT K1, then K3 | — FreeBSD's `sys/riscv/spacemit`, and the specs. Recipes, not frameworks |
| K3's AI harts | — They stay off at first. Using them reopens `scheduler` |

**Exit test.** M6's, on the Orange Pi RV2, then on the BPI-SM10's main harts.

## M10: Remaining boards

One board at a time, in whatever order hardware and need suggest.

| Board | Work | LLD first? |
|---|---|---|
| OptiPlex 3060 | FreeBSD's `ahci` (Intel's RAID-mode ID) and `re` (RTL8168H), VT-d. Its graphics are G8 | — |
| Z690 build server | VT-d, FreeBSD's `igc`, Intel's hybrid cores and Speed Shift, x2APIC with the TSC-deadline timer | — Amendments to `iommu` and `scheduler` if their models do not fit |
| Dragon Q8B | Firmware services for power, clocks and co-processors | ✎ **`qualcomm-services`** (I, C). Several message layers that everything on the board depends on |
| VisionFive 2 | FreeBSD's `sys/riscv/starfive`, and the gaps its spec lists | — Builds on `devices-without-iommu` |
| Mac Pro 6,1 | VT-d, AHCI, the SMC's fan and sensors, one thermal group for three heat sources | — An amendment to `thermal-budget` if its model does not fit |

**The build server and the OptiPlex are shared with AbyssBSD.** The server also runs its builds, CI and benchmarks. Both have FreeBSD on their internal disks, which are never written without the owner's approval. KaneBSD boots there from a USB disk, in a slot agreed with the owner, and the machine goes back to FreeBSD afterwards. Their exit tests therefore boot from USB instead of NVMe.

**Exit test.** M6's on each board, and M7's idle and thermal tests on the Dragon Q8B and the Mac Pro.

## M11: Development machine

The B650E desktop (Ryzen 7 9700X, integrated Radeon, RTX 5070 Ti) is where this project is written. It becomes a target only when the roadmap is nearly complete: after C6, G5 and G7.

| Work | LLD first? |
|---|---|
| The RTX 5070 Ti: Blackwell's firmware start-up and page-table format | — An amendment to `nvidia`, whose interface leaves room for them |
| The board: Realtek 2.5 GbE, two NVMe disks, USB | — Expected to be covered by the X870E's work. Check first |

Until then it only builds and runs QEMU. **Its internal disks hold the owner's work.** Tests boot from a separate disk, mount the internal ones read-only or not at all, and start only with the owner's agreement each time.

**Exit test.** M6's, then a desktop on the RTX 5070 Ti, and a day of building and testing KaneBSD on KaneBSD.

## Track C: Contract breadth

M4 and M5 build what a default installation uses. This track goes on to the charter's guarantee. The order follows measured use, and C1 to C4 can run side by side.

| # | Work | LLD first? | Exit test |
|---|---|---|---|
| C1 | Jails, and a network stack for each | ✎ **`jails`** (C). Creation, removal, and what a removed jail takes with it | `sys/kern` and network tests that use jails equal the baseline |
| C2 | Audit, the MAC framework and its common policies, resource accounting | — `authorization` left their places | `audit` and `mac` tests equal the baseline |
| C3 | `pf`, bridges, VLANs, `epair`, `tun`, lagg | ✎ **`pf`** (C, P). State table concurrency, and rule replacement under load | `netpfil/pf` tests equal the baseline |
| C4 | Crypto framework, then GELI, IPsec, kernel TLS, WireGuard | ✎ **`crypto`** (I, D). One framework with four users, and a fifth if ZFS encrypts | Encrypted disks and tunnels interoperate with the oracle |
| C5 | The rest of `GENERIC`: NFS, FUSE, more GEOM classes, SCTP and others, each built or put on the omission list | ✎ **`nfs`** (P), if it is built. Others: decide when reached | The omission list is complete and published |
| C6 | **The guarantee** | — | All of `/usr/tests` equals the oracle's baseline, less the omission list. FreeBSD builds itself on KaneBSD |

C6 with M6 is the natural point for a first release. That is the owner's call.

## Track G: Graphics

| # | Work | LLD first? | Exit test |
|---|---|---|---|
| G1 | The DRM core's display half, the firmware framebuffer, console hand-over | ✎ **`drm-core`** (I). Handles, object model, the atomic commit, events. ⚗ first: record what libdrm reads on the oracle with `drm-kmod` | A packaged compositor runs with software rendering, in QEMU and on M6's boards. It is a test of the contract, and not our desktop |
| G2 | Buffers, fences, sync objects, shared buffers, submission; virtio-gpu | ✎ **`drm-buffers`** (I, C). Buffer lifetime without shared ownership, the signalling rule, locking many buffers. Read AbyssBSD-v2's code against our rules first | libdrm's tests and igt's core tests agree with the baseline. 3D works through virtio-gpu |
| G3 | Sky1 display: unit, DisplayPort transmitter, PHY, panel | ✎ **`display-chain`** (I, C). The aggregate, adopting firmware's running state, link training | Mode changes and hot-plug on the Orange Pi 6 Plus |
| G4 | Mali-G720 | ✎ **`panthor`** (C, D). Firmware protocol, group slots, device address spaces, reset. Needs `islands` | Mesa renders a desktop. Unbinding under load is clean |
| G5 | Radeon: RDNA2, then Southern Islands | ✎ **`radeon`** (D). What the two share, firmware loading, power tables. A mistake there can overheat a card | Parity with `drm-kmod` on the X870E, then on the build server's RX 6700 XT. The Mac Pro's cards stay within its heat budget |
| G6 | Adreno 690 and the SC8280XP display | ✎ **`adreno`** (C). Its power controller, and address spaces switched through the IOMMU. Needs `qualcomm-services` | As G4, on the Dragon Q8B |
| G7 | NVIDIA, from the `nvidia-nova` spec only | ✎ **`nvidia`** (D). ⚗ first: does the spec cover enough? If not, stop here. Keep the parts that differ on Blackwell behind an interface | As G4, on the X870E's RTX 4070 |
| G8 | Intel generation 9.5 (UHD 630): AbyssBSD-v2's `i915`, ported. Any time after G2, once the OptiPlex 3060 boots | ✎ **`i915`** (C, P). Two contexts at a time per engine, scheduled by the driver; recovering a hung engine; what the display does not see in the processor's caches; ownership in place of the original's sharing | Parity with `drm-kmod` on the OptiPlex 3060. Mesa renders a desktop. Forced hangs recover |

Before G5, G6, G7 and G8 are designed, check whether G4 left the core in the right shape.

## Track H: Input and sound

What people use a machine with, beyond the console and M6's USB keyboard. The interfaces are FreeBSD's.

| # | Work | LLD first? | Exit test |
|---|---|---|---|
| H1 | `/dev/input`, with virtio's keyboard and pointer. With G1 | ✎ **`input`** (I, C). One queue of events for each reader, a device that leaves while it is read, and who has the keyboard: the console or a display's client | libinput's tools print the same events on both kernels, in QEMU |
| H2 | HID over USB: pointers, touchpads, game controllers. Needs M6's `usb` | — `input`, and the HID specification | A controller, a mouse and a keyboard are pulled out and put back under load |
| H3 | Sound: `/dev/dsp` and the mixer, with virtio's, HD Audio's and USB's devices | ✎ **`sound`** (I, C, P). Buffers that are played while they are written, formats and rates, several programs at once, low latency | FreeBSD's own programs play and record without a gap under load. Latency is compared with stock |

H2 and H3 come before games do ([16](design/16-darwin-contract.md#stages), X5).

## Track K: Modules

| # | Work | LLD first? | Exit test |
|---|---|---|---|
| K1 | ⚗ Can a separately linked Swift object be loaded into the running kernel on this toolchain? | — A throwaway trial. Cheap, and worth knowing early | A written answer in [15](design/15-modules.md) |
| K2 | The kernel linker, registration, unloading, `kldload` and its relatives | ✎ **`module-linking`** (I, C). The exported surface, the interface identifier, unload as an ending. Not needed if K1 says no | `kldload` and `kldunload` of a filesystem and a driver under load. The loader preloads one |

## Track U: The desktop

A project beside the kernel ([17](design/17-desktop.md)), built on [Otorongo](https://github.com/JamesKane/Otorongo). Its [stages](design/17-desktop.md#stages) and their tests are there. U0 to U3 run on stock FreeBSD and wait for nothing here. **U0, two small trials, is worth doing soon**: the rest stands on it.

What the kernel owes it: `inotify` (M4), G2, H1, and real-time priority for the thread that shows frames. **U4** is the same desktop on KaneBSD.

## Track Z: ZFS

| # | Work | LLD first? | Exit test |
|---|---|---|---|
| Z0 | **Decide** (charter D6). The on-disk features a pool of the reference release uses, the `/dev/zfs` calls its tools make, which permissive and public sources describe them, and what may be read under which licence. AbyssBSD-v2 measured the OpenZFS route and is evidence for the alternative | — The decision document is the output | D6 is settled in the charter |
| Z1 | Read | ✎ **`zfs-read`** (P). Format, object layer, cache on our page cache, import | A pool written by stock imports read-only, and every file matches by checksum |
| Z2 | Write | ✎ **`zfs-write`** (C, D). Transaction groups, allocation, the intent log, what is on disk at every instant. The most careful LLD in this file | A pool we wrote scrubs clean on stock, and the reverse, also after power is cut at random points |
| Z3 | Root | — | An unmodified root-on-ZFS installation boots, and `zfs`, `zpool` and `bectl` work |

Z1 to Z3 describe the preferred direction, a native implementation. If Z0 chooses OpenZFS as a C module, the exit tests stand, and the LLD becomes the C interface of [15](design/15-modules.md).

## What could change the order

- **The loader refuses our image** (M0 step 2). Our own loader then becomes part of M0, and M1 waits.
- **Swift 6.5 arrives,** with working reference counting for kernel addresses. Re-run the probes, and reconsider D5 between milestones, never inside one.
- **The reference moves.** To 16.0-RELEASE, or by a planned step: at a milestone's start. To pick up the fix for a bug that blocks us: at once, to the first commit that has the fix and builds on all three ISAs. Either way the oracle is rebuilt, its baselines are recorded again, and the ABI checks show what changed. The bug and the commit go into `../freebsd-bugs`.
- **M4 is too large.** If its lists show it, split it at the first login.
