# Prior art: exposing video codecs and NPUs in a POSIX kernel

Status: survey notes, not a design. Input to [09 GPU, NPU, display and media](../design/09-accelerators.md).

> **Provenance.** Built from web-search summaries only. I have not read primary sources (kernel docs, LKML, Mesa docs). Items marked **(verify)** are weakly sourced or may be wrong. Check them against kernel.org / mesa3d.org before they drive a decision.

## 1. Summary

1. **No POSIX standard exists** for either device class. Every system uses device nodes plus `ioctl`. Portability is done in userspace libraries.
2. **Linux is the only large body of prior art.** It has three kernel models:
   - **DRM `accel`** for NPUs.
   - **V4L2 memory-to-memory (M2M)** for codecs, stateful and stateless.
   - **DRM render nodes** for codec engines inside GPUs.
3. **The common substrate** is the same in every design: a buffer object handle, a shareable buffer fd (dma-buf), a fence fd or timeline object (sync_file, `drm_syncobj`), and a per-process context.
4. **Userspace owns the hard parts.** Stateless codecs push bitstream parsing and reference management to userspace. NPU drivers take compiled command streams. Compilers and runtimes sit outside the kernel.
5. **BSDs have almost nothing for NPUs.** FreeBSD, OpenBSD and NetBSD reach GPU video only through ported DRM drivers plus VA-API. This leaves the design space open.

## 2. NPUs

### 2.1 Linux `drivers/accel` (DRM accel)

- Nodes are `/dev/accel/accel*`, separate from `/dev/dri/*`.
- Reuses DRM core: GEM buffer objects, dma-buf import/export, `drm_syncobj`, scheduler, `fdinfo` memory/usage reporting.
- Each driver defines its own UAPI. There is no common "run a tensor graph" ioctl. The common pieces are memory, contexts, submission and sync.
- Policy: an upstream driver needs an open-source userspace stack.

| Driver | Hardware | Notes |
|---|---|---|
| `habanalabs` | Intel Gaudi | Early data-centre precedent |
| `qaic` | Qualcomm Cloud AI 100 | Data centre |
| `ivpu` | Intel Core Ultra NPU | Firmware-driven; OpenVINO / Level Zero in userspace |
| `amdxdna` | AMD Ryzen AI (XDNA) | Spatial array; mailbox to on-chip controllers; XRT in userspace |
| `rocket` | Rockchip RK3588 etc. | Open, reverse-engineered; Mesa Teflon + Gallium driver |
| `ethosu` | Arm Ethos-U | Microcontroller-class NPU **(verify the driver status)** |

### 2.2 Mesa Teflon

- Teflon is a TensorFlow Lite external delegate inside Mesa. It runs on Gallium pipe drivers (`rocket`, `etnaviv`).
- It shows the split: the kernel stays thin (buffers, submit, sync) and the model-to-hardware compiler lives in userspace.
- `etnaviv` handles Vivante NPUs (i.MX 8M Plus, A311D) through a GPU-style kernel driver, so NPU-on-GPU-driver is also a pattern.

### 2.3 Vendor and out-of-tree models

| System | Model | Lesson |
|---|---|---|
| Apple ANE | IOKit user client (`H11ANEIn` **(verify)**), `IOSurface` buffers, private `_ANEClient`; CoreML on top | Shows a handle-plus-shared-surface API. Binary-format compilation stays in userspace |
| Qualcomm Hexagon | FastRPC: RPC from the CPU to a DSP/NPU, with dma-buf shared memory | The accelerator is a remote processor, not a command-ring device |
| Android NNAPI | HAL over vendor drivers; deprecated from Android 15 | Standardising the graph level in the OS API did not last. Vendor runtimes (TFLite, ONNX Runtime) replaced it |
| Asahi ANE (`eiln/ane`) | Reverse-engineered out-of-tree module | Experimental only |
| QNX | Resource manager exposes a path in the POSIX namespace | Fits a microkernel with a user-space driver. Little public detail on NPUs **(verify)** |

## 3. Video codecs

### 3.1 Linux V4L2

- `/dev/video*` M2M device: the `OUTPUT` queue takes input and the `CAPTURE` queue gives output. Buffers use `REQBUFS`, `QBUF`, `DQBUF`, `EXPBUF` and can be dma-bufs.
- **Stateful**: firmware keeps the codec state and parses the bitstream. Userspace feeds an elementary stream. Used by Qualcomm Venus, MediaTek and similar.
- **Stateless**: the hardware is a per-frame math engine. Userspace parses SPS/PPS/slice headers, manages the reference picture list, and sends per-frame parameter controls.
- **Request API** (`/dev/media*`) binds a buffer and its controls into one atomic request. It exists only because of the stateless model.
- Apple AVD in Asahi is reported to be V4L2 stateless with `libva-v4l2-request` bridging to VA-API **(verify)**.

### 3.2 DRM render nodes with VA-API / Vulkan Video

- AMD VCN, Intel media engines and similar blocks sit inside a GPU. They get ring/context submission through the GPU driver at `/dev/dri/renderD*`. VA-API (Mesa, Intel iHD) is the usual userspace.
- Vulkan Video treats decode/encode as queue families. It gives a cross-vendor userspace API above either kernel model.

### 3.3 Userspace APIs above the kernel

| API | Role |
|---|---|
| VA-API | De facto Linux/BSD desktop API. Also the API on OpenBSD (reported 2024 **(verify)**) |
| VDPAU | Legacy NVIDIA-origin API |
| Vulkan Video | Khronos standard, queue-based |
| Android Codec2 | Over V4L2 or vendor HALs, with `AHardwareBuffer` (dma-buf) frames |
| Apple VideoToolbox | Over IOKit |
| FFmpeg / GStreamer | Do bitstream parsing for stateless hardware |

## 4. Shared infrastructure

| Primitive | Linux | Purpose |
|---|---|---|
| Shareable buffer | dma-buf (fd) | Zero-copy between camera, codec, NPU, GPU, display |
| Heap allocation | dma-buf heaps (`/dev/dma_heap/*`), replacing Android `ion` | Allocate by constraint: contiguous, protected, cached |
| Fences | `sync_file` (fd), `drm_syncobj` (timeline) | Order decode, then NPU, then display with no CPU hop |
| Per-process accounting | DRM `fdinfo` | Memory/engine usage by process |
| Device model | Open fd = context | Lifetime tied to the fd, which suits capability and sandbox models |

A decode-to-NPU pipeline is the standard use case, so these primitives should be treated as a unit:

```
decoder -> dma-buf (+ sync_file) -> NPU -> dma-buf (+ sync_file) -> display
```

## 5. BSD and other POSIX systems

| System | Codecs | NPUs |
|---|---|---|
| FreeBSD | GPU video via LinuxKPI DRM + VA-API ports. No V4L2 | None |
| OpenBSD | Imported DRM + VA-API. No stateless V4L2 | None |
| NetBSD | `video(4)` with a V4L2-style API (capture-oriented). Native DRM/KMS layer | None |
| illumos / Solaris | No notable support found | None found |
| QNX / Haiku | Vendor SDKs on QNX (per search, unconfirmed). Nothing notable on Haiku | Vendor SDKs |

Takeaway: FreeBSD would be inventing its own interface. The cheapest compatibility is to let Linux-oriented userspace (Mesa, libva, Level Zero, OpenVINO, FFmpeg) port with small shims.

## 6. Design implications for KaneBSD

These are observations to take into the design, not decisions.

1. **Separate three layers.** The kernel owns buffers, contexts, submission, fences, power and isolation. A userspace driver owns command encoding. A runtime owns graphs and codec parsing.
2. **A common media/compute buffer and fence model** (dma-buf and sync_file equivalents) is worth designing first. It decides whether decode-to-NPU is zero-copy. Aligning the semantics with Linux makes the Mesa and libva ports tractable.
3. **Two codec shapes.** Define a stateless M2M path with request-bundled parameters, and a stateful path. Treat engines embedded in GPUs as ordinary submission contexts on the GPU node.
4. **NPU as a context-plus-submission device**, not a graph device. NNAPI's deprecation is evidence against standardising graphs in the kernel ABI.
5. **Mirror `drivers/accel` conventions** for node naming and `fdinfo` so existing container and permission tooling carries over. A POSIX-visible node under `/dev` also fits the FreeBSD userland guarantee.
6. **Security is the main cost.** Linux NPU drivers parse untrusted command streams in the kernel. Use the project's typed-lifetime approach: validate at the boundary, or use IOMMU-per-context isolation so the kernel does not need to interpret commands.
7. **Open question.** The Linux V4L2 and DRM UAPI are large and Linux-specific. Decide how much of the ABI to copy for compatibility, and how much to redesign.

## 7. Fit with design 09

Design 09 already settles the substrate, so this survey only fills its "Video codecs and NPUs" gap. That section defers the decision on "the interface existing media libraries speak elsewhere, or something of ours".

**Already in 09, and what this survey adds:**

| 09 has | Survey result |
|---|---|
| One buffer type (VM object plus device pager), `Placement`, `imported(BufferRef)` | The same object can back codec and NPU buffers. No new buffer type is needed |
| dma-buf and sync-file as native descriptor kinds, working with `kqueue` and Capsicum | These are exactly the primitives every Linux codec and NPU path uses, so codecs and NPUs add no new descriptor kinds |
| Fence with a `Completer: ~Copyable` and the signalling-context rule | An NPU or codec job is the same shape as a GPU job: it publishes a fence and completes it from an interrupt |
| Render class: per-context queues, dependencies, deadlines, reset through the island | An NPU is a render-class device with a different command format. A stateless codec is a short-job variant of it |
| Power hold on submit, released by the fence. Thermal ceiling from the group | Applies unchanged. NPUs and codec blocks are the engines most likely to share a heatsink with the CPU |
| Render nodes carry GPU-embedded video engines (VCN, Intel media) | Already covered by 09's DRM interface plus VA-API. No new kernel work |

**Things to reconcile:**

1. **`fdinfo`.** Section 4 and recommendation 5 of this survey lean on Linux's per-descriptor statistics. 09 says explicitly that these are not provided. Decide where per-process accelerator usage appears instead. A FreeBSD `sysctl`/`procstat` surface is the likely answer.
2. **Node naming.** 09 uses `/dev/dri/card*` and `renderD*`. Linux NPUs use `/dev/accel/accel*`. Libraries such as Level Zero and OpenVINO look for those paths. Decide whether NPUs get an `accel` node class or sit on render nodes. 09's own L5 layer is also named "accel", which would collide with the Linux term. One of them should be renamed in prose.
3. **Driver names in the version call.** 09 reports Linux driver names because Mesa's loader keys on them. NPU drivers (`rocket`, `ivpu`, `amdxdna`) will need the same treatment if Teflon or vendor runtimes are to run.
4. **Request numbers.** 09 uses FreeBSD's `<sys/ioccom.h>` encoding for DRM. The same applies to any V4L2 or `accel` ioctls we adopt.
5. **Mesa reach.** 09's test and acceptance plan is Mesa-centric. Teflon and Mesa's Gallium NPU drivers (`rocket`, `etnaviv`) fit that plan, since Mesa builds from FreeBSD packages. Codecs through Mesa mean VA-API on DRM, not V4L2.

**Narrowed options for the open question in 09:**

- **A. Codecs and NPUs as DRM-class devices only.** This needs the least new surface. Stateless V4L2 hardware (Rockchip, Allwinner, Apple AVD) would then need DRM-style drivers. That gives up the Linux V4L2 userland for those chips.
- **B. DRM for NPUs and GPU-embedded video, plus a V4L2-compatible memory-to-memory node for standalone codecs.** This adds one new interface but runs FFmpeg, GStreamer and `libva-v4l2-request` with few changes. It costs a large UAPI, including the Request API.
- **C. A native codec interface** (stateless submit over 09's buffers and fences). This is cleanest with 09's types but has no existing consumer. Every library would need a port.

My lean is A for NPUs, and B or C undecided for standalone codecs. That is a judgment from this survey, not a conclusion. The deciding question is which SoC codec blocks KaneBSD's target boards actually have. 09 lists Orange Pi 6 Plus (Sky1), Dragon Q8B (SC8280XP) and Mac Pro 6,1 as targets, and the Sky1 and Qualcomm video blocks need checking against the specs in `../chinese-wall/specs`. I have not done that.

## 8. What the target boards have

Source: the clean room's notes in `chinese-wall/inbox` (only the inbox is visible to me; `specs/` is not). They are observations from the Orange Pi 6 Plus (Sky1, CIXH3010), not finished specs.

### Sky1 video: Arm China "Linlon" VPU

- Decodes H.264, HEVC and VP9. Encodes H.264 and HEVC. Four cores.
- **Firmware-driven.** The host loads a firmware image and talks to it over message rings and buffer descriptors (`FRAME`, `BITSTREAM`, `JOB`, `SET_OPTION`). The firmware parses the bitstream. SPS/PPS go in the bitstream buffers.
- This is the V4L2 *stateful* shape. It is not stateless, so the Request API is not needed for it.
- **Sessions share the cores.** Each session has an LSID and its own device page tables (regions). The firmware time-slices sessions (`SWITCHED_IN`, `SWITCHED_OUT`, `JOB_DEQUEUED`). The client's own pages are mapped into the session's tables, as 09 already describes for device address spaces.
- **Buffer ownership is a state machine.** A decoded frame flagged `REF_FRAME` is still a reference and must not be modified or re-queued until the firmware releases it. A kernel-side lease or typed state fits this better than a refcount.
- **Cache maintenance is the host's job.** Clean on queue and invalidate on return, even for write-combining mappings. This is the per-buffer coherence hook 09 already has.
- **Unreliable under load.** About 2 runs in 100 hang with the firmware silent. This needs the per-job deadline and reset-through-island path from 09's Submission section.
- Needs power-on through ACPI power resources (`CRE0`-`CRE3`, a memory-repair step).

### Sky1 NPU: Arm China "Zhouyi" (Compass AIPU)

- The host builds a **chain of task control blocks (TCBs) in memory**, and the unit runs it. The kernel creates a pool, schedules the chain, takes the completion interrupt, and destroys the pool.
- The compiled graph format is parsed only in userspace. The vendor's userspace driver is Apache-2.0. Its kernel driver and UAPI header are GPL, so they go through the wall.
- The unit **writes into the chain's memory** during a job, so a chain cannot be resubmitted unchanged. Chain, hold TCB and descriptors must be device-writable and are rewritten per run.
- The unit has its own segment MMU (ASID entries) that the chain programs. This supports recommendation 6: isolate with the device MMU instead of parsing commands in the kernel. It needs checking that the kernel can bound what a user-built chain maps.
- Power-on is also ACPI power resources (`NPU0`, `CRE0`-`CRE2`).

### Other boards, from `chinese-wall/specs`

Now that `specs/` is visible: codec and NPU blocks across all boards with specs.

| Board / SoC | Video | NPU / DSP | Spec |
|---|---|---|---|
| Orange Pi 6 Plus (Sky1) | Linlon VPU, firmware-driven, V4L2 stateful `mvxdec` / `mvxenc` | Zhouyi (Compass AIPU), `/dev/aipu` | `linlon-vpu`, `zhouyi-npu` |
| Dragon Q8B (SC8280XP) | Qualcomm Iris VPU 2.0, firmware-driven, V4L2 stateful `qcom-iris-decoder` / `-encoder` | Hexagon v68 CDSP, FastRPC (`/dev/fastrpc-cdsp`), QNN HTP | `qcom-iris-vpu`, `qcom-fastrpc` |
| Mac Pro 6,1 (Southern Islands) | UVD 3.1 decode, VCE 1.0 encode. **Deferred** in that spec (its section 14) | none | `amd-southern-islands` |
| X870E / B650E (RDNA2, Ada, Blackwell) | VCN 3.x. **Out of scope until requested** in `amd-rdna2`. Its UAPI spec only lists a codec capability query | none | `amd-rdna2` |
| SpacemiT K1, K3 | Linlon again, as a delta on Sky1 (`spacemit-k1/23`, `spacemit-k3/18`) | none | |
| VisionFive 2 | Wave511 decode (H.264, H.265), Wave420L encode (H.265), CODAJ12 JPEG. Integration notes only | none | `visionfive2/10` |
| Apple M4 | Absent from the spec, apart from power domains | Absent | `apple-m4` |

Findings:

- **Three codec families, all stateful and firmware-driven.** Linlon and Iris are standalone VPUs with a firmware microcontroller. Both are specified against the **V4L2 stateful M2M ABI**: a decoder node and an encoder node, OUTPUT/CAPTURE queues, `MMAP`, `USERPTR` and `DMABUF` buffers, `EXPBUF`, drain commands, and source-change events. One open file is one session. The specs say the target userspace is FFmpeg and GStreamer (the Linlon spec says the Sky1 patches, the Iris spec adds Chromium). Neither needs the stateless Request API.
- **Iris and Linlon share a shape** (firmware, message queues, per-session limits, formats with vendor-compressed layouts such as Qualcomm UBWC and Arm AFBC). The same V4L2 node can front both.
- **GPU video (UVD/VCE, VCN) is deferred or out of scope** in the Radeon specs. When it comes, it is a ring on the GPU's DRM node, not a new interface.
- **NPUs are three different models**:
  1. **`/dev/aipu` (Zhouyi):** a vendor character device, `ioctl` only (no `read`/`write`), with 26 ioctls. It is buffer allocation, DMA-buf attach, job scheduling by TCB chain, status, cache flush/invalidate, and group/grid ids. One node for the whole NPU, mode 0666 in the vendor driver. The spec's goal is **binary compatibility with the vendor runtime**. Request codes must be accepted exactly, including mismatched direction and size bits, and a 64-bit userspace only. It is not a DRM `accel` driver.
  2. **FastRPC (Hexagon):** a remote-procedure interface to a DSP with its own OS. `/dev/fastrpc-cdsp` and a secure node, 13 ioctls (`INVOKE`, `MEM_MAP` of a dma-buf into the DSP's SMMU, `INIT_CREATE` of a DSP process). The runtime (`libcdsprpc`, QNN HTP) loads signed or unsigned DSP libraries and runs graphs on the DSP by RPC. The kernel sees no commands, only remote calls and shared buffers.
  3. **DRM `accel`** (Linux's Intel, AMD, Rockchip NPUs): none of the target boards use it.
- **Compatibility is with vendor userspace, not with a standard.** For both NPUs the target is the vendor's own runtime (Zhouyi's userspace driver, which is Apache-2.0, and Qualcomm's QNN/`libcdsprpc`). That makes the question "which vendor ABI do we host", not "which standard do we adopt".

### Effect on the options in section 7

- **The codec decision is now mostly made by the specs.** Every standalone codec on the target boards is stateful V4L2 M2M, and the clean room is already writing specs to that ABI. Option B (a V4L2-compatible stateful M2M node) is the one that runs FFmpeg and GStreamer with the clean room's work unchanged. It needs no Request API. Option A would throw that work away. Option C would put a new interface in front of three engines.
- **A V4L2 node is a third kind of device node** beside 09's DRM nodes. It shares 09's buffers (a V4L2 `DMABUF` buffer is 09's dma-buf), fences and power holds. V4L2 buffers have no fences of their own, so the sync-file link between decode and the next stage has to be a deliberate addition. Decide whether to add it, or to rely on queue ordering as Linux V4L2 does.
- **The NPU decision is a compatibility decision.** Two non-DRM vendor ABIs (`/dev/aipu`, FastRPC) are already specified as the target. Option "DRM `accel`" would need a new native UAPI and would break the vendor runtimes. Hosting the vendor ABIs behind 09's buffers is cheaper, and is the same pattern 09 uses for DRM.
- **Open tension with 09's "no unsafe, typed" direction:** the Zhouyi chain is a user-built, device-writable structure that the kernel does not parse. The spec's own isolation story (the unit's segment MMU, per-job ASIDs) has to be audited so one process's chain cannot reach another's memory.

## 9. Suggested follow-ups

- Read primary sources: kernel docs `accel/` and `userspace-api/media/v4l/dev-stateless-decoder`, the Mesa Teflon docs, and the DRM `rocket` / `amdxdna` / `ivpu` UAPI headers.
- Check FreeBSD's current LinuxKPI DRM state and whether any dma-buf / sync_file work exists in `../freebsd-src`.
- Study Fuchsia, Redox and macOS (XNU IOKit) for non-Linux buffer-sharing models.
- Verify every **(verify)** item above.
