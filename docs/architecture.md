# Architecture

*Draft of 2026-12-24.*

## The cake

```text
                    unmodified FreeBSD userland
 ═══════════════════════════════════════════════════════════════════════
 L6  CONTRACT     syscalls · sysctl · devfs & ioctl · kqueue ·
                  shared page · routing messages · kld calls         [13]
 ───────────────────────────────────────────────────────────────────────
 L5  SERVICES     process &      files &      network      graphics,
                  security       storage                   compute, media
                  [10]           [11]         [12]         [09]
 ───────────────────────────────────────────────────────────────────────
 L4  DRIVERS      bus · storage · net · GPU · NPU · display · codec
                  firmware peers      (no unsafe code)           [08,09]
                  ┄ ckpi: C modules built from source (none yet) ┄    [15]
 ───────────────────────────────────────────────────────────────────────
 L3  CORE         POWER            EXECUTION           MEMORY
                  islands          CPU classes         frames
                  performance      engine queues       address spaces
                  thermal budget   contexts            DMA and coherence
                  [04]             [05]                [06]
                  ┄ leases: who may reach a device, and how it ends ┄ [07]
 ───────────────────────────────────────────────────────────────────────
 L2  MACHINE      one typed graph of blocks, islands, buses, IRQs    [03]
                  built from ACPI | devicetree, plus corrections
 ───────────────────────────────────────────────────────────────────────
 L1  ARCH         x86-64      |      ARM64      |      RV64          [02]
 ═══════════════════════════════════════════════════════════════════════
 L0  FIRMWARE     UEFI · loader.efi · ACPI/AML · PSCI/TF-A · SBI · SCMI
     & SILICON    CPU clusters · GPU · NPU · DSP · VPU · display · DMA

 FOUNDATION (used by every layer): types, sync, collections          [01]
 VERIFICATION (tests every layer): stock FreeBSD as the oracle       [14]
```

Numbers in brackets are the [design documents](../README.md).

## Components

```mermaid
flowchart TB
  user["FreeBSD userland"]
  subgraph L6["L6 Contract"]
    sys["Syscall decode"]
    proj["sysctl and devfs projections"]
  end
  subgraph L5["L5 Services"]
    proc["Process and security"]
    vfs["Files and storage"]
    net["Network"]
    accel["Graphics, compute, media"]
  end
  subgraph L4["L4 Drivers"]
    drv["Device drivers"]
    peer["Firmware peers"]
    ckpi["ckpi and C modules"]
  end
  subgraph L3["L3 Core"]
    pow["Power"]
    exec["Execution"]
    mem["Memory"]
  end
  subgraph L2["L2 Machine"]
    graph1["Machine graph"]
  end
  subgraph L1["L1 Arch"]
    arch["x86-64, ARM64, RV64"]
  end
  fw["Firmware and silicon"]

  user --> sys
  user --> proj
  sys --> proc & vfs & net & accel
  proj -. "reads state" .-> pow & exec & mem & graph1
  proc --> exec & mem
  vfs --> mem & drv
  net --> drv
  accel --> exec & mem & drv
  drv --> pow & exec & mem
  drv --> peer
  vfs -. "registered tables" .-> ckpi
  ckpi --> exec & mem
  pow -- "actuator table" --> peer
  exec <-- "energy and capacity" --> pow
  pow & exec & mem --> graph1
  graph1 --> arch
  arch --> fw
  peer --> fw
```

## Rules between layers

1. **Calls go down.** A layer may use anything below it. An upward call is possible only through an interface the lower layer defines. Power, for example, defines the actuator interface, and the SCMI peer in L4 implements it.
2. **The build enforces it.** Each box is one Swift module, or a few. A module is given only the interfaces of the modules below it, so a forbidden `import` does not compile.
3. **`unsafe` lives in L1, in named files of L3, and in the foundation.** The modules of L2, L4, L5 and L6 have an `unsafe` ceiling of zero, and a build check counts it. There are two exceptions. The module `ABI` in L6 turns raw memory into FreeBSD's structures, so that the rest of L6 need not. And `ckpi` in L4 exists to talk to C code, and is not built until a foreign module is accepted ([15](design/15-modules.md)). No other module depends on `ckpi`. Services reach a C module only through the tables it registers.
4. **C and assembly live in L1 and in `ckpi`.** Elsewhere a C header may own a layout or a constant that userland or hardware fixes, and nothing more ([01](design/01-types.md)).
5. **Only L6 knows FreeBSD's formats.** Core state never contains a field that exists only to be copied out by a `sysctl`. L6 renders `kinfo_proc`, `xvnode`, the `dev.` tree and the rest from real state.
6. **Only L2 knows firmware's description language.** No driver calls an ACPI or devicetree function.
7. **Board names appear only in L2.** Drivers see capabilities and parameters.

## Five ideas that shape everything

**Everything that computes is an engine.** A CPU cluster, a Mali GPU and a Zhouyi NPU have different queues but share four properties: an island that powers them, a performance domain, a view of memory and a thermal zone. One vocabulary lets one policy decide how to split a heat budget between them. ([05](design/05-execution.md))

**Power is a precondition, not a callback.** FreeBSD has frameworks for clocks, regulators and resets, and each driver calls them by hand in the right order. Nothing stops a driver from touching a block that is off. Here, registers are reachable only *through* a powered handle, so forgetting does not compile. ([04](design/04-power.md))

**Every ending is designed.** A driver holds a lease, and everything that can reach the device is made from it. Detach, unplug, a hang and a revoked descriptor all end the lease in the same order. GEOM already does this for disks, with its orphan and wither steps. We do it once, for every kind of device. ([07](design/07-lifetimes.md))

**The machine is a graph, resolved before drivers start.** FreeBSD attaches a device tree in passes, and a driver that needs a clock from a provider not yet attached depends on pass numbers chosen by hand. We build the whole graph first, reject cycles, and start a driver when its inputs exist. ([03](design/03-machine-graph.md))

**FreeBSD compatibility is a projection.** `devinfo` shows a single-parent device tree with names such as `nvme0`. `sysctl` shows thousands of values. Inside, there is no such tree, and no state kept for display. The contract is rendered from real state at the edge, so it does not dictate the internals. ([13](design/13-contract.md))

## Walk-throughs

### A program reads a file from an NVMe disk

1. L6 decodes `read(2)`: it checks the descriptor's Capsicum rights and turns the user buffer into a checked range, or returns the errno FreeBSD would.
2. L5 finds the vnode and asks the page cache. The pages are missing, so the filesystem maps file offsets to disk blocks and builds one request.
3. The request passes down the storage graph (partition, then disk) to the NVMe driver in L4.
4. The driver asks L3 for the controller's island. It is on, so the driver receives a powered handle at once. Only now can it name the controller's registers.
5. Memory provides a DMA mapping that the controller can reach, through the IOMMU if there is one. The driver writes the command and rings the doorbell.
6. The interrupt completes the request. The pages become valid, the thread wakes, and L6 copies to the user buffer through the one checked copy routine.
7. When the queue has been empty for an idle interval, the last powered handle is dropped, and the controller moves to a low-power state.

### The SoC gets hot

1. A sensor in a thermal group crosses its passive trip.
2. Power recomputes the group's budget and divides it between CPU clusters, GPU and NPU by current demand, not by whichever driver reacts first.
3. Each performance domain gets a new ceiling. CPU placement sees reduced capacity at once.
4. If a critical trip is reached, shutdown is ordered by the thermal path itself and does not depend on any driver responding.

### Booting

UEFI starts `loader.efi` → the loader reads `/boot/loader.conf`, loads the kernel and any modules, leaves boot services and jumps to the kernel with its metadata → L1 takes over the CPU → L2 parses ACPI or the devicetree into the graph and applies corrections → L3 starts memory, then execution, then power, inheriting whatever firmware left on → L4 drivers start concurrently as their inputs appear → L5 mounts the root → `init` runs as PID 1.

## Source layout (planned)

```text
KaneBSD/
├── foundation/   types, sync, collections, fixed-point, text output
├── arch/         one module; amd64, arm64 and riscv64 assembly and C behind headers
├── machine/      graph, acpi (tables and AML), devicetree, corrections
├── core/         power, exec, mem, lease
├── drivers/      bus, block, net, gpu, npu, media, display, peer, ...
├── services/     process, security, vfs, fs-*, geom, net, accel
├── contract/     abi (FreeBSD's headers, imported), syscall, sysctl, devfs, kld
├── ckpi/         the C interface for foreign modules, if one is ever accepted
├── image/        links one kernel per ISA, and the modules beside it
├── configs/      the reference configuration: GENERIC minus the published list
├── tests/        programs that run on both kernels, and models of concurrent code
├── check/        the model checker those models run in, a host tool
├── tools/        the front-door command, generators, the oracle runner
├── cmake/        toolchain files and the build checks
└── docs/
```

Swift modules are fewer and larger than the boxes above suggest: about one for each directory at the top, and one for each driver. In Embedded Swift a generic used across a module boundary must be inlinable, and a small module costs more than it does in other languages ([01](design/01-types.md)).
