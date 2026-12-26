# Charter

*Draft of 2026-12-24. KaneBSD is a working title.*

## Mission

Build a kernel that runs FreeBSD's unmodified userland on modern 64-bit UEFI machines, written in Embedded Swift, with an internal design that fits those machines.

## Goals

1. **Types as the architecture.** Kernel state is described by enums whose cases carry only the data valid in that state, and by values that cannot be copied or cannot outlive what they depend on. An illegal state should not compile. Where that is impossible, it should be a value that must be handled.
2. **No legacy.** Three 64-bit ISAs, UEFI boot, and no code for machines outside that set.
3. **Heterogeneous compute and power first.** CPU clusters, GPUs, NPUs, DSPs, video and display engines are all *engines*. Each has a power island, a view of memory and a queue discipline. FreeBSD has little here to be compatible with, so this is where the design is freest.
4. **A memory-safe kernel with a small, counted unsafe part.** Swift's strict memory safety is on everywhere. Each module has a ceiling on its `unsafe` uses, and for most modules the ceiling is zero.

## The one constraint

**Userland gets the same guarantees as from a stock kernel.** To make that testable:

> For a pinned revision of FreeBSD and its `GENERIC` kernel on each ISA, any program that works on the stock kernel works on KaneBSD on the same machine, running the userland built from that same revision.

The pinned revision is `main` at `4ae5cb639ea4` (16.0-CURRENT, `__FreeBSD_version` 1600033) until 16.0 is released, or until a bug that blocks us is fixed by a later upstream commit (D1).

Three consequences:

- **A feature may be left out only if a stock kernel can be configured without it.** Every omission is a line in our reference configuration, `GENERIC` minus a published list. The list starts in [What we remove](#what-we-remove).
- **The kernel interface is ours to change.** FreeBSD keeps its in-kernel interface stable only within a stable branch, and only for modules. We run no stock `.ko` file, so we keep none of it ([15](design/15-modules.md)).
- **FreeBSD's userland is closer to its kernel than a program is.** `ps`, `netstat`, `ifconfig`, `gpart` and `devinfo` read structures through `sysctl` and `ioctl` whose layouts change between releases. So the userland and the reference kernel always come from one revision, and moving to a newer revision is a deliberate step: kernel, userland, imported headers and recorded baselines move together.

[Design 13](design/13-contract.md) defines what counts as the contract.

### When stock FreeBSD is wrong

A fault found in FreeBSD goes into `../freebsd-bugs`, with how we know. Then one of two things applies:

- if programs depend on the faulty behaviour, it is contract, and we match it;
- otherwise we do the right thing, and the difference is recorded beside the test that shows it.

Reporting a bug to FreeBSD is the owner's decision, bug by bug.

## Supported machines

All of these must be true:

- **ISA:** x86-64, ARM64 (ARMv8.2 or later) or RV64GC with an MMU. The exact baselines are D10.
- **Boot:** UEFI, through FreeBSD's own `loader.efi` (D2). U-Boot's EFI loader counts as UEFI.
- **Description:** ACPI or a devicetree, as the loader passes them. Where firmware's description is wrong, a correction is data ([03](design/03-machine-graph.md)).

### Target boards

Most of these boards' hardware is described in `../chinese-wall/specs`. The build server's is described in AbyssBSD-v2's `docs/HARDWARE.md`, §7, and the OptiPlex's in its `tests/corpus/opt3060`. A board is a candidate until a milestone names it.

| Board | ISA | Engines beside the CPU | What makes it hard |
|---|---|---|---|
| X870E desktop | x86-64 | Integrated Radeon, RTX 4070 (Ada) | Two GPUs; USB4 tunnels; the NVIDIA card waits on Nova (D15) |
| B650E desktop (Ryzen 7 9700X) | x86-64 | Integrated Radeon, RTX 5070 Ti (Blackwell) | The development machine, so it is a target only when the roadmap is nearly complete. Its NVIDIA card starts its firmware differently from the RTX 4070 |
| Z690 build server (Core i7-12700KF) | x86-64 | Radeon RX 6700 XT (RDNA2) | Performance and efficiency cores in one package, VT-d, I225-V Ethernet. It is shared, and serves AbyssBSD's builds and CI, so its time is booked |
| Dell OptiPlex 3060 Micro (Core i3-8100T) | x86-64 | Intel UHD 630 | Small and plain: four equal cores, 8 GiB of memory. Its SATA controller is in RAID mode. Its GPU shares the processor's memory and needs no firmware files. Shared with AbyssBSD |
| Mac Pro 6,1 | x86-64 | 2 × FirePro D700 | CPU and both GPUs share one heatsink and one fan |
| Orange Pi 6 Plus (CIX Sky1) | ARM64 | Mali-G720, Zhouyi NPU, Linlon VPU, display units, audio DSP | Power and clocks are behind SCMI; five kinds of engine on one heat budget |
| Radxa Dragon Q8B (Qualcomm SC8280XP) | ARM64 | Adreno 690, Hexagon CDSP, Iris VPU, MDSS | Power management is behind RPMh and firmware services |
| Banana Pi BPI-SM10 (SpacemiT K3) | RV64 | GPU, VPU, AI harts | Harts that differ from one another |
| Orange Pi RV2 (SpacemiT K1) | RV64 | GPU, VPU | No IOMMU |
| VisionFive 2 (JH7110) | RV64 | GPU, video codecs | No IOMMU, no cache-management instructions |

QEMU's `q35`, `virt` (ARM64) and `virt` (RV64), each with EDK2 firmware, are permanent targets.

FreeBSD already has drivers for parts of these boards (`sys/riscv/spacemit`, `sys/riscv/starfive`, `std.qcom` on arm64). They are read first, before any spec.

## What we remove

| Removed | Seen by userland? | Covered by |
|---|---|---|
| The i386, armv7 and powerpc ports | No | Different machines |
| BIOS boot, ISA and its hints, the legacy PIC and timer as the primary path | No | Different machines |
| 32-bit programs (`COMPAT_FREEBSD32`) | **Yes: 32-bit binaries do not run** | Reference configuration; D3 |
| System calls kept only for binaries older than the oldest supported release (`COMPAT_FREEBSD4` to `13`) | **Yes: such binaries do not run** | Reference configuration; D4 |
| `/dev/kmem`, `/dev/mem` as a view of kernel structures, and `kvm(3)` on a live kernel | **Yes: `ps -M`, `kgdb` on the live kernel** | D8. The tools' default path is `sysctl`, which works |
| Loading stock `.ko` files | **Yes, but not through the tools:** `kldload pf` works, with our module of that name | [15](design/15-modules.md) |
| Separate clock, regulator, reset and CPU-frequency frameworks | No | Replaced by [04](design/04-power.md) |
| Probe order tuned by pass numbers | No | Replaced by [03](design/03-machine-graph.md) |
| The second scheduler (`SCHED_4BSD`), Xen and Hyper-V guest support, hardware performance counters, and other items to be listed as they are measured | Some | Reference configuration |

"Legacy" means code for absent hardware or for a superseded internal framework. A system call that a current program still makes is not legacy. It is contract.

## Principles

1. **State is a type.** No structure of flags whose combinations are not all meaningful.
2. **Parse at the edge.** Bytes from userland, firmware, disks, networks and devices become typed values once, on entry, or are rejected.
3. **The graph is data.** Dependencies between hardware blocks are declared and resolved, not discovered by attach order.
4. **No register access without power.** A driver cannot name a register unless it holds proof that the block is on.
5. **Every ending is designed.** Detach, unplug, a hung device and a revoked descriptor end in one order, written once.
6. **Firmware is a peer, not an oracle.** Its tables can be wrong and its replies can be malformed. Corrections are data, listed in one place.
7. **Unsafe code is small, named and counted.** Our drivers contain none.
8. **Swift first, C and assembly where Swift cannot reach.** Each C or assembly file says why in its header comment, and that reason is re-examined at every toolchain release ([01](design/01-types.md)).
9. **Read FreeBSD before replacing it.** Odd-looking code often records a hardware fact or a promise to userland. We change the structure and keep the knowledge, with its authors' names.
10. **One mechanism per job.** Adding a mechanism means naming the one it replaces.

## Not goals

- A microkernel. Drivers share the kernel's address space. Module boundaries and Swift's safety provide the isolation, as the cheapest way to match stock performance.
- A stable in-kernel interface, or loading modules built for stock FreeBSD.
- Linux binary compatibility (the Linuxulator), at least until the FreeBSD contract holds.
- Upstreaming to FreeBSD. Bug reports are a separate matter.
- Every FreeBSD driver. We support the target boards and the standard buses.

## Licence and provenance

- **New code is BSD-2-Clause.** Each new file carries `SPDX-License-Identifier: BSD-2-Clause` and its copyright line.
- **A file derived from FreeBSD keeps its authors.** A Swift file translated from, or closely following, a FreeBSD source file keeps that file's copyright lines and licence text in its header, adds ours, and names the source path and commit. Much of the tree is BSD-2-Clause or BSD-3-Clause, and some files carry the University of California's terms or other permissive terms. The header says which.
- **`IMPORTS.tsv` records every derived or copied file:** its path here, the source path, the commit and the licence. A file imported unchanged, such as a FreeBSD header, stays byte-identical, so a diff against its source shows nothing.
- **Not everything in a BSD tree is BSD.** `sys/contrib`, `sys/cddl`, `sys/gnu`, `sys/dts` and `contrib` hold code under CDDL, GPL, dual and other licences. Check each file's header before reading it.
  - **GPL and LGPL code is never read and never imported.** That includes any GPL-licensed tree beside this one. If such a file has been read, report it before writing more code. The desktop, a project of its own, may *link* an LGPL library, only dynamically (the owner, 2026-12-25). GPL never.
  - **MIT-licensed graphics sources** may be read and used, file by file: the DRM user-interface headers, libdrm, Mesa, and those kernel driver files that are MIT. A file taken from one carries its SPDX tag.
  - **`../AbyssBSD-v2` is BSD-2-Clause, by the same owner.** Its design and its drivers may be ported to Swift. A ported file names its source path and commit. Some of its files derive from MIT sources (its Intel graphics driver, for one): their ports stay MIT, with the original notices.
  - **CDDL code** (OpenZFS, DTrace) is never mixed into a BSD-licensed file, and a BSD-licensed file is never translated from it. Whether any of it is ever built, as a separate module under its own licence, is open (D6, D9). Until D6 is settled, treat OpenZFS's sources as not to be read.
- **This project is a clean room.** For hardware that no permissive source describes, we read `../chinese-wall/specs` and that project's README, and nothing else of it. The order is: FreeBSD's own drivers, then other permissive code, then public documents, then the specs.
- **Firmware blobs** keep their own licences and are loaded from the root filesystem, never committed.

## Decisions

**Settled by the owner:** D1 to D5, D8 to D10 and D13, on 2026-12-24, and D11 on 2026-12-25. The rest are **proposed**, and none of them is settled until the owner says so. Each row gives the recommendation and the main alternative. The [roadmap](roadmap.md#decisions-due) says when each is due.

| # | Proposal | Alternative |
|---|---|---|
| D1 | **Settled.** The reference is FreeBSD `main` at `4ae5cb639ea4`, with `GENERIC` on each ISA. It is moved forward early when a bug in it blocks us and a later upstream commit fixes that bug. Otherwise it moves to 16.0-RELEASE when that exists, and afterwards by planned steps | Follow 15-STABLE, which changes less but is already old |
| D2 | **Settled.** The kernel is started by FreeBSD's unmodified `loader.efi`, and reads the metadata it passes. An installed FreeBSD then boots KaneBSD by replacing `/boot/kernel` | Our own UEFI loader. It gives control of the handoff and costs a second no-heap Swift tier and a visible difference in the boot path |
| D3 | **Settled.** No 32-bit programs, on any ISA | Keep `COMPAT_FREEBSD32` on x86-64 and ARM64, as `GENERIC` does |
| D4 | **Settled.** Keep compatibility system calls back to FreeBSD 14, the oldest release supported when the reference was pinned. Drop 4 to 13 | Keep all that `GENERIC` has. The old calls are small, but each is a path to test |
| D5 | **Settled.** The kernel is ownership-only on Swift 6.4: no classes and no reference counting by the language. Retest when 6.5 ships ([01](design/01-types.md)) | Wait for 6.5 before writing kernel code |
| D6 | UFS is the first root filesystem. **How ZFS is supported is to be decided.** The direction preferred is a native implementation that is compatible where it counts: pools on disk, send streams, and the `/dev/zfs` interface that `zfs` and `zpool` use. It is written for this kernel, and does not carry a second operating system's kernel interface with it ([11](design/11-storage.md#zfs)) | Build OpenZFS from source, under CDDL, as a C module ([15](design/15-modules.md)). It works sooner, and brings its Solaris portability layer and a large FreeBSD-shaped interface with it. Or never support ZFS, which most FreeBSD installations use |
| D7 | ACPI's tables and bytecode are read by our own Swift code, tested against ACPICA on the host | Link ACPICA, which is C under a permissive licence and well proven, as FreeBSD does |
| D8 | **Settled.** Crash dumps are in our own format with our own reader. Until there is a disk driver (M3), a dump goes to reserved memory, and `./kb` takes it out of QEMU. `kvm(3)` on a live kernel is not supported | Emit FreeBSD's minidump format. It would still not match FreeBSD's structures, so the tools would misread it |
| D9 | **Settled.** DTrace and `bhyve`'s kernel side come after the contract holds on real hardware. The hooks they need are designed in from the start | Leave them out for good, or build them early |
| D10 | **Settled.** Baselines: x86-64 at the 2013 Mac Pro's Ivy Bridge level; ARM64 at ARMv8.2 with the features the Sky1 and SC8280XP share; RV64GC, with RVA22's extensions used where found | Higher baselines, which would drop the Mac Pro and the VisionFive 2 |
| D11 | **Settled.** The graphics userland is libdrm and Mesa, unmodified, on the DRM device interface under `/dev/dri`, with FreeBSD's request encoding and discovery. That interface is the contract for GPUs and displays ([09](design/09-accelerators.md)). FreeBSD's packaged compositors run on it too, and test that contract. The project's own desktop is another one, beside the kernel ([17](design/17-desktop.md)) | A native interface, which would need our own Mesa back ends |
| D12 | Performance bar: no more than about 5% slower than stock in a micro-benchmark, or 1% in a broad one. Enforced from M7, after the first real machines run. Before that, every gap is published | Decide when there is something to measure |
| D13 | **Settled.** Swift 6.4.4, pinned. Experimental features accepted: `Embedded` and `Lifetimes`. The comparison behind it is in [01](design/01-types.md#why-644) | 6.4.0, the version the idiom guide's probes ran on |
| D14 | The DRM core and every graphics driver are native Swift, following `../AbyssBSD-v2`: no LinuxKPI, no `drm-kmod`, no `unsafe` in drivers. They are written from permissive sources and from `../chinese-wall/specs`, never from GPL source. Display starts on the firmware's framebuffer ([09](design/09-accelerators.md)) | Linux's drivers on a compatibility layer, as stock FreeBSD does: working sooner, with foreign C in the kernel where power and lifetimes matter most |
| D15 | NVIDIA cards get a native driver written from `../chinese-wall/specs/nvidia-nova`, and from nothing else. Nova itself is GPL-2.0, so it is never read here: its facts reach us only through the wall. The bet is that Nova, and so the spec, covers enough by the time those boards are brought up. NVIDIA's own kernel modules are not planned | NVIDIA's modules as a foreign module, with their own userland |

## Milestones

The [roadmap](roadmap.md) lists them, with the parallel tracks, when each decision above is due, and where a low-level design comes before the code.

## Main risks

| Risk | Response |
|---|---|
| The contract is far larger than system calls: the `sysctl` tree, `ioctl`s, `devfs`, routing messages, `kinfo_*` layouts | Measure what the base system uses before building it. Differential testing from M2, the first program. No silent stubs ([13](design/13-contract.md), [14](design/14-verification.md)) |
| Embedded Swift is an experimental feature, and the kernel depends on behaviour of one compiler version | Pin the toolchain. Keep compile probes for every claim, and re-run them on each release. Link checks catch what the language does not ([01](design/01-types.md)) |
| A no-ARC kernel gives up classes, `Array`, `String` and open polymorphism | Design for it from the first line: owned values, method tables, intrusive counts. FreeBSD's own kernel objects are already shaped this way |
| ZFS is very large either way: a compatible rewrite is years of work on a format where a mistake loses data, and OpenZFS as a C module brings a large foreign interface | Decide from measurements (Z0). UFS carries the project until then. Read-only first; writing only after round trips with stock under power cuts |
| Specs are drafts and firmware is closed | Corrections table; hardware-in-the-loop tests; record every surprise |
| Every GPU driver is ours to write, and each is among the largest drivers there are | One GPU at a time, Mali first. A core that absorbs what drivers share. AbyssBSD-v2's working drivers and the specs as sources (D14) |
| Nova, and so the spec written from it, does not cover enough when the NVIDIA boards are brought up | Those cards run on the firmware's framebuffer until it does (D15) |
| Type-driven designs become too clever to change | [01](design/01-types.md) says when *not* to use a type |
