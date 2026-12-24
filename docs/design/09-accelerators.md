# 09 GPU, NPU, display and media

**Purpose.** Run the engines beside the CPU: graphics, neural, video and display. Share buffers between them without copying, and share power and heat with the CPU under one policy.

## Where FreeBSD stands

FreeBSD's base tree has no modern graphics stack. `sys/dev/drm2` is an old copy kept for a few legacy devices. Current graphics comes from a port that carries Linux's drivers over a compatibility layer, under terms we do not read. There is nothing in base for NPUs, and little for hardware video codecs.

So this layer has no FreeBSD internals to keep, and no FreeBSD design to learn from. It has two fixed points:

1. **What graphics userland on FreeBSD calls today.** Mesa, the display servers and their libraries, as FreeBSD's ports build them, open nodes under `/dev/dri` and issue the DRM device interface's ioctls. Charter D11 proposes that interface as the contract.
2. **What the hardware needs.** For the target boards that is in `../chinese-wall/specs`, each statement tagged as hardware fact, as the original system's policy, or as userland interface.

The interface definitions come from the headers that userland itself is built against, which are permissively licensed, and from the specs' interface sections. Each header's licence is checked before it is imported.

## Structure

```text
 L6   /dev/dri/cardN, renderDN ioctls · sync files · buffer descriptors
 ─────────────────────────────────────────────────────────────────────
 L5   accel service
        contexts      who is asking: process, address space, priority
        buffers       object + format + fence, shared between engines
        timelines     fences in order, for each queue
        display       planes, pipes, connectors; an atomic commit is one value
        memory        each context's device address space
 ─────────────────────────────────────────────────────────────────────
 L4   engine drivers: Mali CSF · Adreno · Radeon · NVIDIA · PowerVR
        display drivers · video codecs · NPUs
 ─────────────────────────────────────────────────────────────────────
 L3   engines and fences [05] · islands and budgets [04] · views [06]
```

The service owns what every driver would otherwise write again: contexts, buffer sharing, fences, the display state machine, and the device-side address spaces. A driver owns what is specific to its hardware.

## Buffers

One buffer type crosses every boundary: **an object, a format, and a fence** ([06](06-memory.md)).

- It can be mapped into several device views at once, and into programs.
- Passing it between engines passes a reference. The pixels do not move.
- Its fence says when the last writer finishes. A reader waits on it. Nothing polls.
- To userland it is a descriptor, as the DRM interface defines.

This is the zero-copy path of milestone M5: a decoder writes a frame, the GPU samples it, the display scans the result out.

## Engines

Each engine driver states its class ([05](05-execution.md)):

| Hardware | Class | Kernel's part |
|---|---|---|
| Mali-G720 (Sky1) | Firmware-scheduled | Load firmware, bind contexts to group slots, ring doorbells, handle faults and timeouts |
| NVIDIA RTX 4070, 5070 Ti | Firmware-scheduled | Start the firmware through its chain of trust, then speak its message protocol |
| Adreno 690 | Kernel-scheduled, with a firmware power controller | Ring buffers, preemption, the power controller's message interface |
| Radeon (FirePro D700, integrated) | Kernel-scheduled | Command submission, memory management, power tables |
| PowerVR (the RISC-V boards) | Firmware-scheduled | To be studied. Sources are thin |
| Zhouyi NPU, Hexagon CDSP | Kernel-scheduled; opaque | A job queue; a message transport |
| Linlon, Iris, and other video codecs | Kernel-scheduled, with firmware | Sessions, buffer queues, the firmware protocol |

Common to all, and provided by the service and by L3:

- **Power.** An engine is off when it has no work. Submitting work takes a hold on its island, and the fence releases it ([04](04-power.md)).
- **Heat.** An engine reports demand and receives a ceiling from its thermal group, as a CPU cluster does.
- **Faults and hangs.** A job has a time limit. On expiry the context is marked lost, its fences fail, and the engine is reset through its island. Other contexts continue where the hardware allows.
- **Endings.** A context is a gate. Closing the descriptor, or the process dying, ends it by the path of [07](07-lifetimes.md).

## Display

A display path is planes → pipe → encoder → connector, with a PHY and often a bridge, a panel or a USB-C alternate mode behind it. Those links are edges in the machine graph ([03](03-machine-graph.md)).

- **A commit is one value.** Userland describes the whole wanted state. The service checks it against the hardware's limits, then applies it at a frame boundary, or refuses it whole.
- **The states of a link** (unplugged, detected, training, up, failed) are an enum, and link training is a function over it. DisplayPort training is shared by every transmitter driver.
- **The console.** FreeBSD's `vt(4)` draws on the firmware framebuffer from the first moment. It keeps doing so until a display driver takes over the same pipe, without a blank frame.

## Video and NPU interfaces

FreeBSD defines no native interface for hardware video codecs or NPUs. The specs record the interface the original systems present. The proposal is to follow those for codecs, because existing media libraries speak them, and to decide for NPUs when the first one works, since no FreeBSD userland for them exists to break.

## Order of work

1. The service with a virtual GPU in QEMU (virtio-gpu), which exercises contexts, buffers, fences and the display path with no hardware risk.
2. Display on the Orange Pi 6 Plus: Linlon display unit and DisplayPort transmitter.
3. Mali-G720 on the same board: the first real engine, and the richest power topology.
4. Linlon video and Zhouyi NPU, for the M5 path.
5. Other boards' engines, by milestone.

## Risks

- **Scale.** GPU drivers are the largest drivers there are. One at a time, with the service absorbing what is common.
- **Draft specs.** Every open question in a spec is a test to run on the board. Surprises go back through that project's process, never by reading its sources.
- **The interface is defined elsewhere and moves.** We pin the version that the reference revision's ports are built against, and move it with the reference.
- **NVIDIA.** Its firmware interface is tied to exact firmware versions. One version is supported at a time.

## Open questions

- Is the DRM device interface really the only thing FreeBSD's graphics ports need from the kernel? Measure a desktop session on stock first, as for the base system ([13](13-contract.md)).
- Which interface NPUs present.
- Protected content paths for video, which need firmware cooperation.
- Whether a GPU can be passed to a virtual machine in the first design (charter D9).
