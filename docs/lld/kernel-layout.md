# LLD: `kernel-layout`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Built. The dump has no threads in it before there are any.* M1. High-level design: [02 Ports and boot](../design/02-arch-boot.md), [06 Memory](../design/06-memory.md).

**Purpose.** Fix what assembly, Swift, the page-table walker and the dump reader must all agree on: where things are in the kernel's address space, what each CPU's registers point at, what a trap leaves on the stack, and what a crash dump contains.

## What the experiment showed

Run on 2026-12-24 in QEMU, with stock `loader.efi` and throwaway entry code.

| Question | Answer |
|---|---|
| Can arm64 and riscv64 be at their linked addresses before any Swift runs? | **Yes.** About 90 and 50 lines of assembly build a small boot table, switch, and jump. `kernel_main` then runs unchanged, and the loader's metadata pointer is right as it arrives |
| Does arm64 work at EL2? | **Yes, with one kernel for both.** The entry code sets `E2H` and `TGE` in `HCR_EL2`. After that the `_EL1` register names reach EL2's registers, and all later code is the same |
| Does the loader take separate segments for read-only data and code? | Yes, on all three ISAs |
| Must the entry point avoid the start of a page, as [02](../design/02-arch-boot.md#what-the-loader-accepts) says? | **No. That was a misreading.** The loader refuses an entry address inside page 0 |
| What does amd64's loader leave mapped? | *Source:* with `kernphys`, the first 4 GiB one to one, and 2 GiB at `KERNBASE`. All of it is writable and executable |
| What does per-CPU access cost? | One instruction on amd64, through `%gs`. **On arm64 and riscv64 a naive accessor is two:** read the register, then load. A thread moved between the two reads another CPU's data |
| Does the compiler keep such a value in a register? | A `volatile` read is made again each time. One that is not is kept, also across a call. The second is right for the current thread, and wrong for anything of the CPU |

## The address map

One set of regions on every ISA, at addresses that differ. The bounds are constants, in one file, `arch/AddressMap.swift`. One value is found at boot: `directMapBase`, the physical address where the direct map starts.

| Region | amd64 | arm64 | riscv64 (Sv39) |
|---|---|---|---|
| User | `0` to `0x0000_7fff_ffff_ffff` | `0` to `0x0000_ffff_ffff_ffff` | `0` to `0x0000_003f_ffff_ffff` |
| **Direct map** | `0xffff_8000_0000_0000`, 64 TiB | `0xffff_8000_0000_0000`, 64 TiB | `0xffff_ffd0_0000_0000`, 128 GiB |
| **Frame records** | `0xffff_e000_0000_0000`, 1 TiB | `0xffff_e000_0000_0000`, 1 TiB | `0xffff_ffc8_0000_0000`, 4 GiB |
| **Dynamic** | `0xffff_f000_0000_0000`, 1 TiB | `0xffff_f000_0000_0000`, 1 TiB | `0xffff_ffc1_0000_0000`, 16 GiB |
| **Image** | `0xffff_ffff_8000_0000`, 2 GiB | `0xffff_0000_0000_0000`, 1 GiB | `0xffff_ffc0_0000_0000`, 1 GiB |

- **Image**: at stock's `KERNBASE`, because the loader and the code model need that. Read-only data, code and writable data are three segments, each on its own pages.
- **Direct map**: all RAM, and nothing but RAM, never executable. RAM is every EFI type that is ordinary memory, also what is never given out, such as ACPI's tables. Left out is only what a devicetree marks `no-map`. `directMapBase` is the lowest such address rounded down to 1 GiB, so that RV64's 128 GiB are not spent on a hole. Devices are not in it: on arm64 one page mapped with two memory types is undefined behaviour.
- **Frame records**: a flat array indexed by frame number, counted from the start of the direct map. Only the parts that describe RAM have memory behind them. It allows 64 bytes for a record, which is the ceiling for `kernel-memory`.
- **Dynamic**: kernel stacks, per-CPU areas, device registers and large allocations. Its first slot is kept for the early console's registers.
- What is in no region is never mapped. The regions do not touch, so an overrun ends in a fault.

**No kernel page is writable and executable**, by any address. The direct map's alias of the image's code and read-only data is mapped read-only.

RAM beyond the direct map's size, or beyond the 16 TiB that `kernel-memory`'s frame numbers reach, is not used, and the kernel says so at boot. 57-bit addresses, Sv48 and arm64's 52-bit ones are not turned on.

## From the loader to Swift

| Step | amd64 | arm64 | riscv64 |
|---|---|---|---|
| 1. Mask interrupts | `cli` | `DAIF` | `sstatus.SIE`, `sie` |
| 2. Settle the CPU | Check for NX and set `EFER.NXE`. Set `CR0.WP` | MMU off. At EL2, turn on VHE; without VHE there, stop. And `SPSel` to 1, since firmware may run on `SP_EL0` | — |
| 3. **Boot table** | The loader's | See below | See below |
| 4. Jump to the linked address | Already there | `br` | Through `stvec` and `jr` |
| 5. Stack, per-CPU register, vectors | Also our own GDT, TSS and IDT: the loader leaves its own GDT and no TSS | All | All |
| 6. `kernel_main` | All | All | All |

**The boot table** on arm64 and riscv64 is made in assembly, in `.bss`, which the loader has zeroed. It maps:

- the image and what the loader put after it, up to the metadata, at the linked address, in 2 MiB pieces, writable and executable. Not the whole GiB: what else is in it may be a device;
- one to one, the 2 MiB with the code that turns translation on;
- on arm64, one to one, the first GiB as device memory for the early console. Not if the image is in that GiB: such a board has no early console until the final table.

| Fact | Consequence |
|---|---|
| The MMU is off for a while on arm64 | It is safe because the loader cleans the image and the metadata to memory (`stand/efi/loader/arch/arm64/exec.c`). What the entry code writes meanwhile, it then invalidates from the cache |
| The metadata and any preloaded file lie just past the image | If the metadata is more than a GiB from the image's start, the entry code stops. It also stops if the image is above 512 GiB (arm64) or 256 GiB (riscv64) in memory. The linker script cannot see this case |
| `metadata` is a usable address from step 6 until the switch | `Handoff` loses `runningAt` and `linkedAt`, and gains `imagePhysical`. After the switch `BootInfo` is made again over the direct map, where the list, the environment and the devicetree stay for good |
| ACPI's tables may be anywhere in RAM | They are read only when the direct map is on |
| Before step 6 there is no console | An early stop is a halt without a message. [02](../design/02-arch-boot.md) lists the reasons |

**The final table** is built by `kernel-memory`'s walker, from pages in `.bss`. No memory is given out before the switch, so the loader's own tables, in use on amd64, stay whole.

**The switch is one routine in assembly for each ISA**, since on arm64 no code may run from an address whose translation is being replaced:

```c
/* arch/<isa>/start.S. Interrupts masked. Returns on the new table. */
void	 table_switch(uint64_t root_physical);
```

Right after it the caller calls `console_moved(address)`, which tells L1 where the early console's registers are now. Nothing is logged between the two.

| ISA | Steps |
|---|---|
| arm64 | Jump to its one-to-one address. Point `TTBR1` at an empty table, `isb`, `tlbi vmalle1`, `dsb`, `isb`. Only then the new root, `isb`. Jump back. Point `TTBR0` at the empty table. Old and new translations of one address are never live together: their sizes differ, and real CPUs may then fault or use a wrong one. QEMU shows nothing of this |
| riscv64 | Write `satp`, then `sfence.vma`. The routine is at the same address in both tables |
| amd64 | Write `CR3`. The loader's entries are not global |

**The start table** is for CPUs that start with translation off, and need one address that is the same before and after. Its kernel half **is** the final table's: the same `TTBR1` root on arm64, and the same root entries on amd64 and riscv64. Its user half maps only the start page one to one, readable and executable. `kernel-memory` builds it together with the final table. So a started CPU has its stack and its area from the first instruction, and leaves the start table by dropping the user half.

## Page tables

L1 describes the tables. The walker and all policy are in `core`.

```swift
// [kernel] sketch
public protocol PageTableLayout {               // a value: it holds the CPU's features
    var topLevel: Int { get }                   // 3, 3, 2. Level 0 has 4 KiB leaves, 1 has 2 MiB, 2 has 1 GiB
    func isLeafAllowed(at level: Int) -> Bool
    func leaf(_ at: Address<Physical>, level: Int, _ access: Access, _ type: MemoryType) throws(Errno) -> Entry
    func table(_ at: Address<Physical>) -> Entry
    func decode(_ entry: Entry, level: Int) -> EntryKind        // .none, .table(at), .leaf(at, access, type)
}

public struct Access: Equatable {
    public enum Protection { case read, readWrite, readExecute }        // there is no other
    public let protection: Protection, isUser: Bool, isGlobal: Bool
}
public enum MemoryType { case normal, writeCombining, device }

// Only for the ISA that is built:
public func publish(_ range: PageRange)         // after making entries valid
public func invalidateHere(_ range: PageRange)  // this CPU
public func invalidateHere()                    // this CPU, everything, global entries too
```

- **The three layouts are always compiled**, on every ISA and on the host, and tested there. Only `publish` and `invalidateHere` are `#if arch`.
- **Levels count from the leaf up**, on every ISA. The manuals count in three different ways.

| | amd64 | arm64 | riscv64 |
|---|---|---|---|
| Kernel's root | Upper half of `CR3`'s table, the same in every address space | `TTBR1_EL1` | Upper half of `satp`'s table, the same in every space |
| `normal`, `writeCombining`, `device` | `PAT`, set by us: WB, WC, UC | `MAIR`: normal, normal non-cached, device nGnRE | With `Svpbmt`: PMA, NC, IO. Without: `normal` and `device` are the platform's own, and `writeCombining` throws `EOPNOTSUPP` |
| 1 GiB leaves | If `CPUID` has them | Yes | Yes |
| Accessed and dirty, kernel pages | Set in advance | Set in advance | Set in advance |
| `publish` | Nothing | `dsb ishst`, `isb` | `sfence.vma` here, and SBI's remote fence for every other CPU that is on |

- **riscv64 may remember that an entry was invalid**, on every hart. If a hart met that on a new stack, its trap entry would fault on the same stack, without end. So a new kernel mapping is fenced everywhere before anyone hears of it. That is rare, since zones map nothing.
- **A live kernel mapping is never changed in size, address or memory type.** It may only lose rights, or end. So arm64's break-before-make does not arise in the kernel's half, and nobody faults in the middle of a change.
- Where the kernel's half is shared by copying root entries (amd64, riscv64), all of those entries are made at boot and never change. So a new kernel mapping never has to be copied into every address space.
- Page-table pages of the kernel's half are never freed. For programs they are, and M2 adds what `invalidate` must know for that.
- Invalidating on other CPUs is `kernel-memory`'s shoot-down.

## What the registers hold

| | amd64 | arm64 | riscv64 |
|---|---|---|---|
| This CPU's area, in the kernel | `%gs` base | `TPIDR_EL1` | `tp` |
| The same, while a program runs | `KERNEL_GS_BASE` | `TPIDR_EL1` | `sscratch`. In the kernel `sscratch` is 0, and that is how a trap knows where it came from |
| Current thread | `%gs:thread` | `SP_EL0`, a copy of `thread` in the area | `thread(tp)` |

**The current thread is one instruction everywhere**, so it is right even if the thread moves just before or after. Its accessor is not `volatile`. When a trap comes from a program on arm64, `SP_EL0` is the program's stack: it is saved, and loaded again from the area.

**Everything else in the CPU's area needs a proof that the thread stays put:**

```swift
public protocol StaysPut: Context, ~Copyable {}        // foundation: Spinning, InInterrupt, Masked, Pinned
public func cpuId(_ context: inout some StaysPut & ~Copyable) -> UInt32
public func cpuHint() -> UInt32                        // may be out of date when it returns
public func currentThread() -> UnsafeMutableRawPointer // threads gives it a type
public func setCurrentThread(_: UnsafeMutableRawPointer, stackTop: UInt64)     // both copies, and TSS.RSP0
```

Like every token it is passed `inout`, so it cannot be kept.

```c
/* arch/include/percpu.h. Assembly reads these by offset. */
struct percpu {
	struct percpu	*self;			/* 0 */
	void		*thread;		/* 8 */
	uint32_t	 id;			/* 16: ours, from 0. A CPU that did not start leaves a hole */
	uint32_t	 hardware_id_low;	/* 20: for messages. The full one is in the CPU table */
	uint64_t	 scratch[2];		/* 24: for the first instructions of a trap */
	uint64_t	*port;			/* 40: each port's own. amd64: the address of TSS.RSP0 */
	uint64_t	 kernel_stack_top;	/* 48: of the current thread */
	uint64_t	 emergency_stack_top;	/* 56 */
	uint64_t	 on_emergency_stack;	/* 64 */
};
```

The offsets are pinned by `static_assert` and given to assembly as constants. The structure holds only what assembly needs. A Swift module that keeps something for each CPU has its own array, indexed by `id`.

## Stacks

```text
 slot, 32 KiB, aligned to 32 KiB
 ├── 16 KiB  never mapped
 └── 16 KiB  stack, growing down from the slot's end
```

- 16 KiB is what stock uses. The guard is as large as the stack, so that one bit tells a good stack pointer from an overflow: **bit 14 is set in every address of a stack, and clear in its guard.**
- **Overflow is found before the trap entry writes anything.** On arm64 and riscv64 the entry code moves the stack pointer, tests bit 14, and if it is clear goes to the CPU's emergency stack. On amd64 the CPU itself fails to push, and takes a double fault, which has a stack of its own. All three end in a panic that names the thread.
- On arm64 the test needs no free register: adding a register to `sp`, and subtracting, exchanges the two in place.
- **Emergency stacks are slots too**, so the test works on them. There are four on amd64 (double fault, NMI, machine check, debug) and one elsewhere. A second overflow, with `on_emergency_stack` set, halts at once: it must not start again at the top, over live frames.
- Each CPU's area holds its `struct percpu` and, on amd64, its GDT and TSS. It is in the dynamic region.
- **CPU 0's area, first stack and emergency stacks are in `.bss`**, laid out as slots, because it needs them in step 5. They stay there. Their guards are unmapped in the final table.

## Traps

**The frame** has FreeBSD's `struct trapframe` layout on each ISA, written again in `arch/include/trapframe.h` with a check against the imported one. It is not contract. What is (`mcontext_t`, `struct reg`) has nearly the same order, so filling them stays simple, and FreeBSD's documents about the entry paths apply.

```swift
// [kernel] sketch
public enum Trap {
    case page(PageFault)
    case breakpoint, singleStep
    case illegalInstruction
    case arithmetic
    case alignment(address: UInt64?)            // amd64 does not say where
    case machineCheck, nonMaskable, doubleFault, stackOverflow
    case systemCall
    case interrupt(InterruptSource)
    case unknown(code: UInt64, value: UInt64)
}
public struct PageFault { let address: UInt64; let wanted: Wanted; let isFromUser: Bool; let isPresent: Bool? }   // nil: the CPU does not say
public struct InterruptSource { let vector: UInt32 }    // amd64: the vector. riscv64: the cause. arm64: 0 for IRQ, 1 for FIQ

public struct TrapHandlers {                    // `@convention(thin)`: an ordinary stored function is counted at each call
    var interrupt: (InterruptSource, inout TrapFrame, inout InInterrupt) -> Void   // the frame is for a stop, where that is no NMI
    var trap: (Trap, inout TrapFrame, inout InInterrupt) -> Disposition         // .handled, .unhandled
    var nonMaskable: (inout TrapFrame) -> Void                                  // no token, so it can take no lock
    var beforeReturn: (inout TrapFrame) -> Void                                 // threads' preemption check
}
```

1. Assembly saves the frame, and calls `trap_enter(frame)` with interrupts masked.
2. Swift decodes the cause into a `Trap`. An interrupt goes to `interrupt`.
3. Every other trap goes to `trap`, with interrupts still masked. If it is `.unhandled`, that is a panic. Until `TrapHandlers` is started, `trap_enter` asks `Late.isStarted`, and every trap is a panic.
4. `beforeReturn` is called when the trap interrupted code that had interrupts on, **and not for a trap taken on an emergency stack**: a thread must never be left there. Then assembly restores the frame.

No trap from the kernel turns interrupts on while it is handled. For page faults and system calls of programs, M2 adds that, with a `Sleepable`.

| Rule | Why |
|---|---|
| **riscv64: `tp` is not restored on return to the kernel** | A thread that was preempted in the trap may go on on another hart, and the frame has the old one's `tp`. The same holds for anything else that names the CPU |
| A trap in the kernel that no one handles is a panic, with the frame, the backtrace and the thread | Swift's own checks end in a trap instruction. They arrive here as `illegalInstruction` or `breakpoint`, and the panic says which source line |
| A page fault inside the user-copy routine continues at the address its table gives | The table is the linker section `.fixups`: pairs of addresses. M1 has the mechanism and a test. The copy routines are M2's |
| amd64: NMI, machine check, debug and double fault do not trust `%gs` | They can arrive between a program's `%gs` and ours. The CPU's area is stored at the top of each emergency stack, and is loaded from there. A test of the sign of the old value would not do: with `FSGSBASE` a program can put any address there |
| amd64: the segment selectors are stock's | Programs see `%cs` and `%ss` in signal frames |
| Entry code is in its own section, `.text.trap` | Ivy Bridge and Coffee Lake need a separate table while programs run (Meltdown). That comes with those boards, in M10, and must be able to map this code alone |

**Interrupts nest only in this way:** an interrupt handler runs with interrupts masked, on the stack of the thread it interrupted. An NMI can arrive at any time. Its handler gets no token, so it cannot take a lock, and it does not log. A second NMI during the first halts the CPU.

## Switching

```c
/* arch/<isa>/switch.S. Returns, on the new stack, the thread that was left. */
void	*context_switch(uint64_t *save_sp, uint64_t new_sp, void *previous);
/* Prepares a new stack: the first switch to it calls entry(left, argument). */
uint64_t thread_prepare(uint64_t stack_top, void (*entry)(void *left, uint64_t argument), uint64_t argument);
```

- It saves the registers that a C function must preserve, and nothing else: `rbx rbp r12`–`r15`; `x19`–`x30`; `ra s0`–`s11`. They are pushed on the stack. The stack pointer itself is saved in the top word of the stack, `save_sp`, where no Swift code sees it. So every stack is used from 16 bytes below its end. `setCurrentThread` takes the end, and sees to that for traps from programs.
- Floating-point registers belong to programs, and wait for M2. The kernel has none in use.
- The caller has interrupts masked, and calls `setCurrentThread` before the switch. Who may touch a thread between leaving it and arriving elsewhere is `threads`' question.

## Starting a CPU

**The start page** holds `secondary_start` and two constants beside it, which it reads relative to the program counter: the start table's root, and the linked address to go on at. They are written once, before the switch to the final table, while the page can still be written. After that it is read-only like all code.

`prepareStart` fills in the start block, and `giveUpStart` takes it back, under these names on every ISA.

**The start block** is ordinary data, read at its linked address, once the start table is on:

```c
struct start_block {
	uint64_t	 expected;	/* the hardware id that is asked for. Or NONE, or ARRIVED */
	uint64_t	 stack_top;
	struct percpu	*area;
};
```

- The new CPU, still without a stack, **exchanges its own hardware id in `expected` for `ARRIVED`**, by compare-and-exchange. If that fails, it halts for ever. Only then does it read the rest. CPU 0 gives up on it by exchanging the same id for `NONE`. So a CPU that comes too late can never use what was prepared for the next one.
- There is one block, so CPUs start one at a time.

| | amd64 | arm64 | riscv64 |
|---|---|---|---|
| How it is asked | INIT and SIPI | PSCI `CPU_ON`, by `smc` or `hvc` as firmware says. At EL2 always `smc`. `Platform` tells L1 which | SBI `hart_start` |
| It arrives | In 16-bit mode, below 1 MiB | MMU off, at the level CPU 0 was entered at | Translation off, S-mode |
| The start page | One of the two kept below 1 MiB, with the code copied in. The other is the start table's root | The image's own | The image's own |
| Also | The start table's root is below 4 GiB, because the switch to long mode loads 32 bits | The two constants are cleaned to memory after they are written, since the CPU reads them without its cache | — |

`secondary_start` does steps 1, 2, 4 and 5 above on the start table, with the claim before step 5, and calls `secondary_main(percpu)`.

## The order of the boot

Across all four designs. Each step needs only what is above it.

| CPU 0 | What is there afterwards |
|---|---|
| 1. Entry, in assembly | Boot table, first stack, CPU 0's area, emergency stacks, vectors |
| 2. `kernel_main` | The early console. `Late` values, from a small static area. `BootInfo` |
| 3. `kernel-memory` 1 to 3 | `directMapBase`, set once in `arch`. The final table and the start table. The console at its new address. `BootInfo` over the direct map |
| 4. `kernel-memory` 4 to 7 | Frames, zones, CPU 0's caches |
| 5. The boot code becomes a thread | A current thread, so `withPinned` and `Mapping.end` work. It cannot sleep yet, and nothing in 6 and 7 does |
| 6. `machine-graph` | The graph |
| 7. `Platform` | Controllers, the counter, CPU 0's timer, the console. The trap handlers |
| 8. The scheduler | CPU 0's run queue, idle thread and reaper. **Interrupts go on here, for the first time** |
| 9. The other CPUs, one after another | |

| Another CPU | |
|---|---|
| 1. `secondary_start` | The claim, its stack and area |
| 2. `secondary_main` | The final table alone; its features |
| 3. The two `startHere` of `machine-graph` | Its interrupts and its timer, still masked |
| 4. `kernel-memory`'s steps for a CPU that starts | It is *on*. Interrupts go on |
| 5. It becomes its idle thread | It may be given threads |

## The crash dump

A dump is a file of our own (D8), little-endian, written in one pass from start to end, so that the same code can later write it to a disk.

| Part | Contents |
|---|---|
| Header, one page | Magic `KANEDUMP`, version, ISA, page size, build ID of the kernel (a section of its own in `kernel.ld`), physical address of the page-table root, `directMapBase`, address-map constants, number of CPUs, sizes of the parts, a flag for "cut short" |
| Panic | The text, and the CPU it happened on |
| CPUs | For each: `id`, hardware id, current thread, and the frame of the interrupt or trap that stopped it. `arch` keeps a pointer to that frame for each CPU, `stoppedFrame` |
| Runs | A table of `(first physical page, count)`, sorted |
| Pages | The contents of those runs, in order |

- **What is saved** is decided in this order until there is no more room, and then sorted: the message buffer, the image's writable data, the per-CPU areas, stacks, the page tables of the kernel, the frame records, and then the zones' pages. Program memory is not.
- **Where**: until M3 there is no disk driver. A boot setting, `debug.kane.dump_memory`, keeps a piece of RAM aside for it. The panic prints the physical address and size, and `./kb` takes it out of QEMU through its machine protocol (`pmemsave`).
- **Writing it takes no lock and allocates nothing.** The other CPUs have been stopped first, by NMI on amd64 and by an interrupt elsewhere. A CPU that does not answer in one second is named, and the dump goes on: on arm64 and riscv64 one that has interrupts masked never answers, and what it was changing may be saved half done.
- After the CPUs comes a table of the threads: id, name, state, CPU, saved stack pointer, stack. The header has the message buffer's address too. A second boot setting, `debug.kane.debugger=1`, lets a panic end in the debugger (`core/Debugger.swift`), on the console.
- `./kb dump <file>` prints the panic, a symbolised backtrace for each CPU and each thread, and the message buffer. It checks the build ID against the kernel's ELF file, and refuses another one.

## Failures

| Failure | Result |
|---|---|
| No VHE at EL2, no NX, metadata out of reach | Halt, without a message: there is no console yet |
| No memory map from the loader | Panic on the early console |
| A trap before the vectors are ours | On arm64 and riscv64, the first instructions point them at a loop. A debugger attached to QEMU sees where |
| A trap inside the panic code | One short line, and halt |

## Tests

- **On the host**: `leaf` and `decode` are inverse for every protection, type and allowed level, on all three layouts and with each optional feature on and off. The regions of each map do not overlap, and are aligned to a root entry where they must be.
- **In the kernel, on three ISAs**: each `Trap` is provoked and decoded; a write to code, to read-only data and to their aliases in the direct map faults; so does running data; a stack overflow is a panic that names the thread; a frame survives a trap with every register holding a known value, except those that name the CPU; two contexts switch back and forth with every saved register checked.
- **What QEMU cannot show**: conflicts in the TLB, memory read around the cache, remembered invalid entries. These rules rest on review until M6, and each has a comment in the code that says so.
- arm64 runs twice: with QEMU's firmware at EL1, and at EL2.
- **The dump**: a kernel that panics on purpose is dumped, and `./kb dump` finds the function that panicked, on each CPU.

## Jobs

| Job | Files |
|---|---|
| Shared, before the others | `arch/CpuTable.swift` (`CpuSet` with 256 CPUs, our numbers and the hardware's, filled by `threads`), `arch/AddressMap.swift`, `arch/PageTable.swift` (the protocol), `arch/Trap.swift` (the enum and handlers), `arch/PerCpu.swift`, `arch/include/{percpu,trapframe,switch}.h`, `image/kernel.ld`. What `foundation` gains is listed in [`threads`](threads.md#what-this-adds-elsewhere) |
| One for each ISA | `arch/<isa>/{entry,trap,switch,start}.S`, `arch/PageTable+<ISA>.swift`, `arch/Trap+<ISA>.swift` |
| Dump, debugger | `core/{Dump,Debugger}.swift`, `core/exec/Stop.swift`, `tools/Sources/KBCore/DumpReader.swift` |

## Left out

- The walker, the final table's contents and shoot-down: `kernel-memory`. `Pinned`, preemption and the race of a thread that is being left: `threads`.
- The system-call path, user copy, floating-point state and signals: M2. Meltdown's separate table: M10.
- Accessed and dirty bits kept by software: M2, with programs' pages.
- Address randomisation, UEFI's runtime services, hot-plugged memory.

## What the owner decided

1. **Our own address map.** It keeps stock's `KERNBASE`, and nothing else of stock's map. One shape on three ISAs makes the walker, the dump and the tests the same everywhere. No program sees these addresses except as opaque numbers. *Recommended.*
2. **16 KiB stacks with a guard as large.** The guard costs address space, no memory. *Recommended.*

## What the first review changed

Fable found eight errors and sixteen gaps. The largest: the start table did not map the stack that a new CPU uses; arm64's change of tables could leave two translations of one address live; `tp` came back from a frame after a thread had moved; a trap on an emergency stack could turn interrupts on.

Two were solved in another way than proposed. riscv64 fences a new mapping on every hart, instead of repairing the fault that a missed fence causes. And no memory at all is given out while the loader's tables are in use, so none of theirs can be.

The review of all four together added the order of the boot, the claim on the start block, and that no thread is left on an emergency stack.
