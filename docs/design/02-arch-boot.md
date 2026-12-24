# 02 Ports and boot

**Purpose.** Hold everything that depends on the ISA or on how the machine starts, behind one interface, so that no layer above L1 contains `#if arch`.

## What it replaces

FreeBSD has a directory for each port (`sys/amd64`, `sys/arm64`, `sys/riscv`, with `sys/x86` shared), each holding its own `locore`, `machdep`, `pmap`, trap code, interrupt code and bus glue. Much of that is not about the ISA at all. A `pmap` is mostly policy shared by all three, and `machdep` is mostly boot bookkeeping.

Here L1 holds only what differs between the ISAs. Page-table *policy* is in [06](06-memory.md), interrupt *routing* is in [03](03-machine-graph.md), and CPU *placement* is in [05](05-execution.md).

## What L1 provides

| Interface | Contents |
|---|---|
| Entry | Receive control from the loader, set up a stack and per-CPU pointer, call the kernel's main function |
| Traps | Vectors, the saved frame, the decode of a fault into a common enum |
| System call entry | The fast path into L6, the return path, and signal trampoline support |
| Context | Switch between threads; save and restore of FPU and vector state, sized at run time |
| CPUs | Start and stop secondary CPUs; idle instructions; per-CPU data |
| Page tables | The per-ISA layout: levels, entry encoding, leaf sizes, TLB invalidation. The walker itself is generic over this |
| User copy | Copy in, copy out and the fetch and store calls, with a fault fixup table |
| Interrupt controllers | APIC and MSI; GICv3 and ITS; PLIC, AIA and SBI |
| Clocks | The timer and the counter on each ISA |
| Firmware calls | UEFI runtime services, PSCI, SBI |
| Features | One typed set of CPU features per CPU, parsed once |

L1 is **one Swift module** with `#if arch(...)` inside it, plus assembly and C headers for each ISA. Separate modules for each ISA would force every generic across the boundary to be inlinable, for no gain: only one ISA is ever linked.

### What is assembly, what is C, what is Swift

| Code | Form |
|---|---|
| Vectors, entry, secondary-CPU start, context switch, user copy | `.S`, one file per job per ISA. They must be symbols |
| System registers, barriers, interrupt masking, `cpuid`, cache maintenance | `static inline` C with `__asm__`, in a per-ISA header. They inline into Swift |
| Trap frames, per-CPU layout, anything assembly reads by offset | C headers with `static_assert` |
| Everything else: decode, feature parsing, controller drivers, the page-table layout | Swift |

## Boot

### The handoff

The kernel is an ELF file at `/boot/kernel/kernel`, started by FreeBSD's `loader.efi` (charter D2). The loader has already read `/boot/loader.conf`, loaded the kernel and any modules, collected the environment, and left boot services. It passes one pointer to a list of metadata records. We read these:

| Record | Gives |
|---|---|
| Kernel and module entries | Where each loaded file is, its name and type, its ELF headers and symbols |
| Environment | `loader.conf` settings and tunables, as `name=value` strings |
| Boot flags | Single-user, verbose, ask for root, and so on |
| EFI memory map | What memory exists and what firmware keeps |
| EFI framebuffer | The early console's pixels |
| Devicetree blob | On boards described by a devicetree |
| Firmware handle | The EFI system table, and through it ACPI's root pointer |
| Kernel end | Where free memory starts |

The records are parsed once, at the edge, into one typed `BootInfo` value. Nothing after that step reads the raw list. The record layout comes from FreeBSD's own header, imported unchanged ([01](01-types.md)).

### What the loader accepts

Measured in M0 with the reference revision's unmodified `loader.efi`, under UEFI firmware in QEMU, on all three ISAs. It starts our kernel on each. "Source" marks a rule read in `stand/` and not provoked.

| Rule | How we know |
|---|---|
| ELF64 for the right machine, with program headers inside the first 4 KiB of the file | Source |
| Fixed address (`ET_EXEC`). `ET_DYN` means a module: "can't load module before kernel" | Tried on amd64 |
| A `PT_DYNAMIC` segment that is not empty. Without one: "can't load 'kernel'", and no reason given | Tried on amd64 |
| Symbols are looked up through `DT_HASH`, so the image needs the old hash table (`--hash-style=sysv`) | Source |
| The entry address is not inside page 0. Any other address will do, also the start of a page | Source, and tried on all three |
| Read-only data, code and writable data may be three segments | Tried on all three |
| Only `PT_LOAD` segments are loaded, and the loader zeroes what lies beyond the file's data | Source |

lld writes a dynamic section into a fixed-address image only when a shared library is linked, so the build links an empty one, as stock does. Our image has two loadable segments today: headers, read-only data and code (read, execute), then data (read, write). M1 makes it three ([`kernel-layout`](../lld/kernel-layout.md)).

| | amd64 | arm64 | riscv64 |
|---|---|---|---|
| Linked at | `0xffffffff80200000` | `0xffff000000000000` | `0xffffffc000000000` |
| Loaded at | Any 2 MiB boundary | Any 2 MiB boundary | Any 2 MiB boundary |
| Entered at | The linked address | The physical address | The physical address |
| Metadata pointer | `4(%rsp)`, 32 bits, less `KERNBASE` | `x0`, a linked address | `a0`, a linked address |
| End of the kernel | `8(%rsp)`, in the same form | Metadata only | Metadata only |

- **The metadata pointer is not usable as it arrives on arm64 and riscv64.** It is an address in the kernel's linked range, and nothing maps that range yet. So M1's entry code there makes a small table of its own first, in assembly, and jumps to the linked address. Swift then finds the pointer right as it arrives ([`kernel-layout`](../lld/kernel-layout.md#from-the-loader-to-swift)).
- **amd64 needs the symbol `kernphys`.** With it, the loader leaves the kernel where it was loaded and maps it there. Without it, the loader copies the kernel to physical 2 MiB. Both start; we have the symbol.

### The CPU at entry

These are the values seen in QEMU. What another machine's firmware leaves can differ, so the entry code relies only on the last column.

| ISA | Seen | Relied on |
|---|---|---|
| amd64 | Long mode on the loader's tables. `CR0` `0x80010033` (paging, write-protect), `CR4` `0x668`, `EFER` `0xd00` (no-execute on) | Long mode, and the kernel mapped where it is linked |
| arm64, firmware at EL1 | `SCTLR_EL1` `0x30d0198d`: MMU and caches on, firmware's identity map in `TTBR0` | Running from the physical address, with memory readable there |
| arm64, firmware at EL2 | `SCTLR_EL2` `0x100d`: the same, at EL2 | The same. The entry code reads `CurrentEL` |
| riscv64 | S-mode, `satp` mode 10: firmware's identity map, five levels | Running from the physical address, with memory readable there |

The entry code masks interrupts itself on every ISA and brings its own stack. It does not use the loader's.

### Order

1. **L1 entry.** Stack, per-CPU pointer, early console (the framebuffer or a UART named in the environment).
2. **Parse `BootInfo`.** A malformed record is a boot failure with a message, not undefined behaviour.
3. **Memory, first stage.** A frame allocator over the EFI map; the kernel's own page tables; the direct map ([06](06-memory.md)).
4. **L2.** ACPI tables or the devicetree become the machine graph ([03](03-machine-graph.md)).
5. **Interrupts and time.** The controller and timer the graph names.
6. **L3.** Memory's later stages, then execution (threads, the scheduler), then power, which inherits whatever firmware left on.
7. **Secondary CPUs.** Started through the graph's method: ACPI's tables on x86-64, PSCI on ARM64, SBI on RV64.
8. **L4.** Drivers start concurrently as their inputs appear.
9. **L5.** The root is mounted, from what `vfs.root.mountfrom` or the loader names.
10. **L6.** `init` runs as PID 1, found the way FreeBSD finds it (`init_path`).

The exact order of M1, for the first CPU and the others, is in [`kernel-layout`](../lld/kernel-layout.md#the-order-of-the-boot).

Each stage takes the previous stage's result as a value and returns its own. A stage cannot run early, because it cannot name what it needs.

### Tunables

The loader's environment is contract: users set `hw.`, `kern.`, `vfs.` and `debug.` tunables in `loader.conf`, and `kenv(1)` reads them back. A tunable is declared with its type and range beside the code that uses it, and is parsed once. An unknown name is kept for `kenv` and otherwise ignored, as on stock.

## The three ports

| | x86-64 | ARM64 | RV64 |
|---|---|---|---|
| Baseline (charter D10) | Ivy Bridge level | ARMv8.2 | RV64GC, with RVA22 extensions used where found |
| Privilege | Ring 0 | EL1, or EL2 with VHE where the loader leaves us there | S-mode |
| Description | ACPI | ACPI or devicetree | Devicetree |
| Interrupts | x2APIC, MSI | GICv3, ITS | PLIC or AIA |
| CPU start | ACPI's processor table | PSCI | SBI HSM |
| Timer | TSC deadline, HPET as fallback | Generic timer | SBI timer or Sstc |
| IOMMU | VT-d, AMD-Vi | SMMUv3 | RISC-V IOMMU, often absent |
| Page sizes | 4K, 2M, 1G | 4K, 2M, 1G | 4K, 2M, 1G |

Userland sees the port through `uname -m`, the auxiliary vector, `hw.machine` and the signal frame. These match stock exactly ([13](13-contract.md)).

### Differences that reach other layers

- **Harts that differ** (SpacemiT K3). Features are per CPU, not global, and [05](05-execution.md) places threads by them.
- **No IOMMU, no cache-management instructions** (VisionFive 2). [06](06-memory.md) carries coherence as a property of each device's view of memory.
- **EL2.** Where firmware starts us at EL2, we stay there with VHE, which keeps the way open for a hypervisor (charter D9).

## Open questions

- Kernel address randomisation: the loader refuses a relocatable kernel and never relocates one, but it accepts any physical address. Would the kernel's own first code have to relocate it, and is that worth it?
- What does real firmware leave in the CPU at entry? QEMU's is measured above. Each board adds a row when it is brought up.
- The early console on boards with no framebuffer and no standard UART.
