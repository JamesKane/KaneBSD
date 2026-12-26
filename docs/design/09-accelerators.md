# 09 GPU, NPU, display and media

**Purpose.** Run the engines beside the CPU: graphics, neural, video and display. Share buffers between them without copying, and share power and heat with the CPU under one policy.

## Direction

**The DRM user interface as FreeBSD's ports see it, implemented natively, with no LinuxKPI and no `drm-kmod`** (charter D11, D14).

FreeBSD's base tree has no modern graphics stack. Stock FreeBSD gets one from `drm-kmod`: Linux's driver tree on a compatibility layer. We take from that arrangement only what userland can see, and write everything behind it ourselves.

This is the direction `../AbyssBSD-v2` has already taken and proven. Its kernel is BSD-2-Clause, by the same owner, with a native DRM core and native drivers for the firmware framebuffer, virtio-gpu, the Sky1 display chain, Mali (`panthor`), and Radeon from RDNA2 back to Southern Islands, written from clean-room specifications. Its design (`docs/GRAPHICS.md`, ADR-0025 there) is the model for this document, and its drivers are permissive sources that may be ported to Swift, with attribution ([08](08-drivers.md), charter "Licence and provenance").

| Part | Choice |
|---|---|
| Userland | libdrm and Mesa, unmodified. Above them the project's own desktop ([17](17-desktop.md)). Wayland compositors and Xorg from FreeBSD's packages run too, and test the contract |
| Interface | `/dev/dri/card<N>` and `renderD<128+N>`: ioctls, events read from the file, `mmap` at offsets the driver returns, `poll` and `kqueue` |
| Core | Ours, in Swift: files and handles, buffer sharing, fences, the display object model and its atomic commit |
| Drivers | Ours, in Swift, with no `unsafe`, under the driver model of [08](08-drivers.md) |
| Hardware facts | Permissive sources first, checked file by file; then `../chinese-wall/specs` |
| NVIDIA | A native driver from the `nvidia-nova` spec, through the wall only ([below](#nvidia)) |

**Why not a new interface.** It would mean new Vulkan and GL drivers for every GPU, which is decades of Mesa's work. **Why not Linux's drivers on a compatibility layer.** It would put a large body of foreign C, with its own ideas of power, memory and lifetime, in the one part of the kernel where the charter's ideas matter most.

## The contract

Details that decide whether packaged userland runs:

- **Request numbers are FreeBSD's.** libdrm on FreeBSD is built with `<sys/ioccom.h>`, whose encoding of direction and size differs from Linux's. The dispatcher decodes FreeBSD's.
- **Structure rules are DRM's.** A caller may pass a structure shorter or longer than the kernel's. A shorter one is zero-extended. A longer one is cut, and a driver whose interface demands a zero tail checks it.
- **Driver names are Linux's** in the version call (`panthor`, `msm`, `amdgpu`, `virtio_gpu`), because Mesa's loader picks its driver by them.
- **Discovery is FreeBSD's:** the `hw.dri.*` and `dev.drm.*` nodes that libdrm reads there, device nodes owned by `root:video` with mode 0660, and the `devd` events on hot-plug. These are recorded from the reference system with `drm-kmod` and reproduced exactly.
- **Two new descriptor kinds.** A shared buffer (dma-buf) and a sync file are descriptors that pass over UNIX sockets, can be mapped, and work with `kqueue`. Stock FreeBSD keeps them inside its compatibility layer. Here they are file types of our own, which `procstat -f` will show as unknown until told otherwise.
- **Capsicum and jails.** A render node, a shared buffer and a sync file work in capability mode, so a sandboxed client can render. Nodes are hidden from jails unless `devfs` rules expose them.
- **Not provided:** Linux's `sysfs`, `udev`, `debugfs` and per-descriptor statistics. Where userland needs what they give, it gets FreeBSD's equivalent: `sysctl` and `devd`.

The interface structures come from the DRM user-interface headers, which are MIT-licensed, imported as [13](13-contract.md) imports FreeBSD's.

## Structure

```text
 userland   Mesa (panvk, Turnip, RADV, Venus) · libdrm · compositor
 ─────────────────────────────────────────────────────────────────────────────
 L6         /dev/dri/cardN, renderDN · shared-buffer and sync-file descriptors
 ─────────────────────────────────────────────────────────────────────────────
 L5  accel  ioctl dispatch · handles · buffer sharing · sync objects
            render class: queues, dependencies, timeouts
            display class: CRTCs, planes, encoders, connectors; one atomic commit path
            fences · reservations · the lock for several buffers at once
 ─────────────────────────────────────────────────────────────────────────────
 L4         firmware framebuffer · virtio-gpu · panthor · display chains · Radeon · msm …
            libraries, host-tested: EDID · DisplayPort link training · pixel formats · commit checks
 ─────────────────────────────────────────────────────────────────────────────
 L3         engines and fences [05] · islands and budgets [04] · buffers and device views [06] · leases [07]
```

## Memory

One buffer type stands behind every handle, every shared buffer, every scan-out surface and every GPU allocation: a VM object with a device pager ([06](06-memory.md)).

```swift
// [kernel] sketch
enum Backing {
    case system                         // ordinary pages; swappable while unpinned
    case contiguous(RegionId)           // scan-out without an IOMMU; firmware buffers
    case deviceLocal(BarRange)          // memory on a discrete card; evicted to .system
    case imported(BufferRef)            // another device's buffer, attached
}

struct Placement {                      // chosen by the driver, per buffer
    let backing: Backing
    let cacheMode: CacheMode            // write-back, write-combined, uncached
    let coherent: Bool                  // does the device see the CPU's writes without a flush?
}
```

- **One core for both kinds of machine.** On a system-on-chip whose engines share the CPU's memory, moving a buffer between devices is mapping the same pages. On a discrete card it may be device-local, and sharing it moves it to system pages.
- **Coherence is per buffer, not per architecture.** The Sky1's and the SC8280XP's display and graphics engines do not snoop the CPU's caches. The core calls the driver's sync operations at the hand-off points. A snooping device costs nothing.
- **A buffer can outlive its driver.** It is counted, and held by handles, descriptors, mappings and jobs in flight. When the driver's lease ends, its device mappings are gone, and a program touching device-local pages gets `SIGBUS` ([07](07-lifetimes.md)).
- **Device address spaces belong to the memory layer, not the driver.** A GPU translates through its own page tables, or through an IOMMU context. The driver supplies the table *format* as data. It maps buffers and never sees a physical address. Table memory for a bind is allocated before the operation enters a fence's signalling path.
- **Reclaim.** Idle, unpinned buffers are a reclaim source for the page daemon. Reclaim may wait on fences, so nothing that signals a fence may wait on reclaim.

## Synchronisation

| Object | What it is | Seen by userland as |
|---|---|---|
| Fence | A one-shot completion with an outcome | Inside the three below |
| Sync object | A holder for one fence, or a timeline of points | A handle on the DRM file |
| Sync file | A descriptor holding one fence | A descriptor: `kqueue` fires on completion |
| Reservation | A buffer's list of fences by use | Implicit ordering for programs that do not use explicit sync |

**Finishing a fence is a right, held as a value.** Creating a fence gives the fence and a `Completer: ~Copyable`. Completing or failing consumes it, so a fence finishes once. Dropping it fails the fence, so an early return or a queue torn down with a job in it leaves nobody waiting for ever. Whoever keeps one on behalf of a device keeps a deadline with it.

**The signalling rule is a context.** Between publishing a fence and finishing it, code must not sleep for memory, take a lock that is ever held while doing so, or wait on a fence that could depend on this one. That is the defining bug class of GPU drivers. Here the path runs under a token that cannot produce `Sleepable` ([05](05-execution.md)), and allocation on it comes from pools reserved beforehand.

**Locking several buffers** for one submission needs a lock where the younger of two contenders backs off and retries. FreeBSD has none outside its compatibility layer. [05](05-execution.md) provides one, and the lock-order checker knows it.

## Submission

GPUs differ in who schedules ([05](05-execution.md)'s engine classes). The core provides the common part once: a queue for each context with DRM's priorities, a job held until the fences it depends on have signalled, a deadline for each job, and recovery when one passes: reset the engine through its island, mark the guilty context lost, fail its fences. Submission runs in the calling thread as far as the doorbell. Completion runs from the interrupt.

## Display

- **Object model:** DRM's CRTCs, planes, encoders, connectors, bridges and panels, with typed properties.
- **One commit path.** Atomic commits and the older calls both build a whole new display state. It is checked whole, by pure code that is tested on the host, then applied at a frame boundary or refused.
- **A display is several devices:** on Sky1, a display unit, a DisplayPort transmitter, a USB-C combo PHY, a panel and a backlight. Each is a driver offering a narrow interface. An aggregate node appears when its members have started ([03](03-machine-graph.md)), owns the device node, and goes away first when a member does.
- **Link state** (unplugged, detected, training, up, failed) is an enum, and DisplayPort link training is a library function over it, with a simulator for host tests. EDID from a monitor is untrusted input, parsed by fuzzed code.
- **Backlights** are FreeBSD's `backlight(9)` devices, so `backlight(8)` works.

### Firmware hand-over

1. The console draws on the framebuffer UEFI left running.
2. **A firmware-framebuffer driver** offers that surface through the display interface: one CRTC, one plane, one connector, the current mode only. Every UEFI machine and QEMU has a `/dev/dri/card0` from the first day, and a compositor runs on it with software rendering.
3. A native display driver for the same output **adopts** the running state: no reset, read the current mode and scan-out address. The firmware-framebuffer driver then detaches.
4. `vt(4)`, FreeBSD's console, moves to the new device, stops drawing while a display client holds it, and takes the screen back for a panic.

## Engines and drivers

| Order | Driver | Hardware | Why here |
|---|---|---|---|
| 1 | Firmware framebuffer | Any UEFI machine, QEMU | Exercises the file, handles, the display core, events and console hand-over with no GPU |
| 2 | virtio-gpu: 2D, then 3D | QEMU | The test vehicle for fences, sync objects, shared buffers and submission |
| 3 | Sky1 display: display unit, DisplayPort transmitter, combo PHY, panel, backlight | Orange Pi 6 Plus | Specs exist. The first real display path |
| 4 | `panthor` (Mali-G720) | Orange Pi 6 Plus | Specs exist. The hardest test of firmware loading, device page tables and the scheduler, on the richest power topology |
| 5 | Radeon, RDNA2 | X870E's integrated GPU, then the build server's RX 6700 XT | Its reference sources are largely MIT. Stock FreeBSD drives it, so there is a baseline to compare with |
| 6 | Radeon, Southern Islands | Mac Pro 6,1 | Two cards and a CPU on one heatsink: the thermal design's test |
| 7 | `msm` (Adreno 690) and the SC8280XP display | Dragon Q8B | Specs exist. Depends on that board's power peers and IOMMU |
| 8 | NVIDIA, Ada | X870E's RTX 4070 | [Below](#nvidia) |
| 9 | NVIDIA, Blackwell | B650E's RTX 5070 Ti | The development machine: last ([roadmap](../roadmap.md#m11-development-machine)) |
| Any time after 2 | Intel, generation 9.5 | OptiPlex 3060's UHD 630 | Ported from AbyssBSD-v2's native `i915` ([below](#intel)). Simple to start: no firmware files, no memory of its own. Stock FreeBSD drives it, so there is a baseline |
| Later | PowerVR | The RISC-V boards | Sources are thin |

Every one of them gets from L3 what a ported driver could not be given cleanly:

- **Power.** An engine is off when it has no work. Submitting takes a hold on its island, and the fence releases it ([04](04-power.md)). Registers are reachable only through a powered handle.
- **Heat.** An engine reports demand and receives a ceiling from its thermal group, as a CPU cluster does.
- **Endings.** A context is a gate. Unbinding a GPU under load leaves no mapping the device can reach, and userland sees an error and `SIGBUS`, never a kernel fault.

## Intel

The source is AbyssBSD-v2's native driver, not `drm-kmod`. On 2026-12-24 it was being finished on the branch `dell-drivers`, and its design is `docs/INTEL-GPU.md` there. We port from its `main` once it is merged, at a recorded commit.

- **Licence.** Most of its files derive from the MIT-licensed `i915` and are MIT, with Intel's notices. The ports keep both. The original has a few files without an MIT notice. AbyssBSD-v2 did not read them, and neither do we.
- **Scope.** Generation 9.5 only, with the differences between chips as data.

## NVIDIA

The driver is native, and written **through the wall only** (charter D15). Nova, the open driver being written for these cards, is GPL-2.0. It is never read here. Its facts reach us as `../chinese-wall/specs/nvidia-nova`, which already describes identification, the Video BIOS, the firmware start-up chain, the message queues to the firmware, and the device interface that userland uses.

The bet is on timing: that by the time an NVIDIA board is brought up, Nova has gone far enough for the spec written from it to cover a working driver. What the spec lacks is asked of the wall, not looked up.

There are two cards, a generation apart. The RTX 4070 (Ada, in the X870E) comes first. The RTX 5070 Ti (Blackwell, in the development machine) follows much later. The spec describes a different firmware start-up chain and a newer page-table format for it, so those two parts are kept behind an interface from the start.

Most of the work on these cards is done by firmware, and the kernel's part is starting it and speaking its protocol. Until the driver exists, an NVIDIA card runs on the firmware framebuffer, which on the X870E is the boot display.

## Video codecs and NPUs

FreeBSD has no kernel interface for hardware video codecs, and none for NPUs. They share this document's buffers and fences, but need their own decision on what programs see: the interface existing media libraries speak elsewhere, or something of ours. That is a separate document, written when the first display and GPU work.

## Testing

- **Host:** EDID parsing and link training against captured data, fuzzed. Commit checks against recorded display states. The fence hand-over in the model checker ([14](14-verification.md)).
- **Differential:** libdrm's own test programs on both kernels, the stock one with `drm-kmod`, on the same machine.
- **Conformance:** the DRM core and display tests of igt, and the Vulkan and GL conformance suites for Mesa's drivers, compared test by test with stock's result where stock has the driver.
- **Acceptance:** an unmodified compositor from FreeBSD's packages, with a terminal and a 3D benchmark on screen, captured on the machine under test. It is a test of the contract, which our own desktop does not replace.
- **Detach under load,** with an empty ledger ([07](07-lifetimes.md)).

## Risks

- **Scale.** Each GPU driver is among the largest drivers there are. One at a time, with the core absorbing what is common. AbyssBSD-v2's review of its own tree lists what its drivers duplicated (identity publication, device-completed fences, range allocators, argument access). Those belong in the core from the start.
- **Draft specs.** Every open question in a spec is a test to run on the board. Surprises go back through that project's process.
- **No baseline where FreeBSD has no driver** (Mali, Adreno). Those results are recorded and do not gate.
- **The interface is defined elsewhere and moves.** We pin the version that the reference revision's ports are built against.
- **The `nvidia-nova` spec does not cover enough when we are ready,** because Nova itself has not got there. Then the cards wait on the firmware framebuffer.

## Open questions

- What exactly does libdrm on FreeBSD read to find devices, and which privileges guard the display master? Record from the reference system before writing the core.
- How much of AbyssBSD-v2's graphics code is ported, and how much is written again for an ownership-only Swift kernel? Its buffer and fence types lean on shared ownership that we do not have.
- The interface for video codecs and NPUs.
- Which FreeBSD privilege stands for the one Linux requires for high-priority GPU contexts.
- Display stream compression, multi-stream transport, variable refresh, HDR. Not needed first. The property model leaves room.
- Passing a GPU to a virtual machine (charter D9).
