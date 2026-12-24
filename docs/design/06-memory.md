# 06 Memory

**Purpose.** Own physical memory, address spaces, kernel allocation, and the views of memory that devices have.

## What it replaces

FreeBSD's virtual memory system descends from Mach: `vm_map` and its entries, `vm_object` with shadow chains for copy-on-write, pagers, a machine-dependent `pmap` for each port, the page queues and the page daemon, superpage reservations, the UMA zone allocator, and `bus_dma(9)` for devices. It is a good design and it performs well. We keep its ideas and its visible behaviour. What changes is the structure:

| FreeBSD | Here |
|---|---|
| A full `pmap` for each port, each several thousand lines | One page-table walker, generic over a per-ISA layout ([02](02-arch-boot.md)). The policy is written once |
| A page's state held in flags and queue fields that several locks guard | A page's state is one enum, and each transition is a function |
| `bus_dma` tags and maps built by each driver, with coherence and bounce decisions spread through the ports | A device's **memory view** is an edge in the machine graph. Mapping for DMA is one typed operation |
| A device's memory can be freed while the device may still write to it | Memory lent to a device is held back until the device is known to have stopped ([07](07-lifetimes.md)) |

## Frames

A frame is a physical page. Its record is small and of fixed size, checked at build time. The low-level design is [`kernel-memory`](../lld/kernel-memory.md). It has the first of these states, and later milestones add theirs.

```swift
// [kernel] sketch
enum FrameState {
    case free(order: UInt8)
    case kernel(owner: KernelUse)
    case object(ObjectRef, queue: PageQueue)   // file or anonymous memory
    case pageTable(level: UInt8)
    case lent(to: LeaseId)                     // a device can reach it
    case quarantined(from: LeaseId)            // the device may still write to it
    case reserved(firmware: FirmwareUse)
}
```

- **NUMA domains** are kept, as `cpuset` and the domain policies are contract.
- **Superpages** are provided by reservation and promotion, as in FreeBSD. Programs expect them without asking.
- **`lent` and `quarantined`** are the states FreeBSD does not have. A frame that a device can reach by DMA does not return to the free list until the device's lease has ended and its last transfer is known to be over.

## Address spaces

The model is FreeBSD's, because `mmap`, `fork`, `minherit`, `mlock`, `madvise` and what `procstat -v` prints are all contract and all follow from it.

- An address space is an ordered map of entries. Each entry names an **object**, an offset, a protection, a maximum protection and an inheritance.
- An object is a set of pages with a **backing**, as one enum: anonymous (swap), a vnode, a device, physical, or a shadow of another object for copy-on-write.
- A fault walks the entry, then the object chain, then the backing.
- The page-table side is a cache of that truth. It can be thrown away and rebuilt, which is how unmapping from a device or revoking a mapping is done.

Types carry what C leaves to convention: user addresses and kernel addresses are different types, a range from userland is checked once at the edge and travels as a checked value, and only the one user-copy routine may touch it ([02](02-arch-boot.md)).

**No mapping is both writable and executable in the kernel.** For programs, the per-process controls of `procctl(2)` and the `kern.elf64.*` settings behave as on stock, including address-space randomisation.

## Reclaim and swap

The page daemon, the active, inactive and laundry queues, and swap are kept in outline. What programs and administrators observe is contract: `vm.stats.*`, `vm.vmtotal`, `swapinfo`, the out-of-memory killer's choices, and that `mlock`ed memory stays.

Kernel subsystems that cache things (vnodes, the buffer cache, ZFS's ARC) register a **shrinker**: one interface through which the page daemon asks for memory back. FreeBSD does this with low-memory events. A typed interface with a required answer replaces them.

## Kernel allocation

- **A zone allocator** in the shape of UMA: one zone for each type, per-CPU caches, slabs from the frame allocator. `vmstat -z` and `vmstat -m` read zone and type statistics through `sysctl`. They are rendered from our zones, under FreeBSD's names where a zone has the same meaning.
- **Every allocation can fail, and says so.** It returns an optional or throws ([01](01-types.md)). An allocation that may wait needs `inout Sleepable` ([05](05-execution.md)). One that does not wait may be made in an interrupt handler too, which stock forbids. That replaces `M_WAITOK` and `M_NOWAIT` flags with something the compiler checks.
- **Zeroed large tables and stacks** are placed in `.bss` by assembly, not made by Swift globals.
- **Kernel stacks** have guard pages. Overflow is a clean panic with the thread's name.
- **Failure injection.** A test build can make any allocation fail on a schedule ([14](14-verification.md)).

## Device views

A device does not see physical memory. It sees a view:

| Property of a view | Examples |
|---|---|
| Translation | None; a fixed offset; an IOMMU domain |
| Reach | 32 bits; 40 bits; all of memory |
| Coherence | The device and CPU caches agree; they do not, and the kernel must flush |
| Isolation | Its own IOMMU domain; shared with other devices; none |

The view comes from the machine graph ([03](03-machine-graph.md)), where a correction can fix firmware that reports it wrongly. Drivers ask for a mapping and get a typed result:

```swift
// [kernel] sketch
let mapping = try lease.mapForDevice(buffer, direction: .toDevice, sleepable)
// mapping: DmaMapping, ~Copyable. Its bus address is valid only while it lives.
queue.submit(command, at: mapping.busAddress)
// ... completion ...
mapping.finish()        // consuming: sync, unmap, return frames from `lent`
```

- **Direction is part of the type**, so the cache maintenance for each direction cannot be forgotten.
- **Bounce buffers** are used when a device cannot reach the memory. The driver does not know.
- **No IOMMU** (Orange Pi RV2, VisionFive 2): the view has no isolation. The quarantine rule still holds, and it is the only protection there.
- **With an IOMMU** (VT-d, AMD-Vi, SMMUv3, the RISC-V IOMMU): each lease gets a domain. Ending the lease removes the device's access before anything else.

## Buffers shared between engines

One buffer type serves the GPU, display, video, NPU and network: an object, a format, and a [fence](05-execution.md). It can be mapped into several device views and into programs at once. [09](09-accelerators.md) builds on it.

## What userland sees

`mmap` and its relatives, `shm_open`, `memfd`, SysV shared memory, `mincore`, `procstat -v`, `vmstat`, `swapinfo`, `top`'s memory lines, `kern.ipc.*` limits, `vm.*` tunables that administrators set, and resource limits. Each is rendered or behaves as on stock ([13](13-contract.md)).

## Open questions

- ZFS keeps its own large cache, which must size itself against the page daemon. Is the shrinker enough, or should a native ZFS use the page cache directly ([11](11-storage.md#zfs))?
- How much of the `vm.*` tree is read by programs, as opposed to by people. Measure before rendering.
- Large pages in device views, and their interaction with quarantine.
