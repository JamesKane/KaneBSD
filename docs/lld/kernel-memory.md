# LLD: `kernel-memory`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Built, with its models.* M1. High-level design: [06 Memory](../design/06-memory.md). It builds on [`kernel-layout`](kernel-layout.md), and `threads` builds on it.

**Purpose.** Hand out physical memory, map it for the kernel, and give the rest of the kernel an allocator that works from any code and on every CPU at once. Say who may wait, for what, and with what held.

## Overview

| Part | Hands out | Kept in | Lock |
|---|---|---|---|
| Boot memory | Runs of RAM, before anything else exists | A fixed array | None: one CPU |
| **Frames** | Blocks of 4 KiB to 16 MiB, aligned to their size | Buddy lists through the frame records | One spin lock for each NUMA domain |
| **Zones** | Items of one size | Slabs of frames, seen through the direct map | One spin lock for each zone |
| **CPU caches** | The same items up to 8 KiB, and single frames, without a lock | Two magazines for each CPU and zone | None: interrupts masked |
| **Mappings** | Address space in the dynamic region, with frames or a device behind it | Buddy lists of 32 KiB slots | One spin lock |

**Zone memory is never mapped or unmapped.** It is used through the direct map, so allocating and freeing it changes no page table and needs no shoot-down. Only mappings do: stacks, per-CPU areas, device registers, and buffers of more than 64 KiB.

## Files

| File | Contents | Runs on the host too |
|---|---|---|
| `core/mem/BootMemory.swift` | The memory map, cleaned and cut. *Built* | Yes |
| `core/mem/MemoryRuns.swift` | The cleaned map as a value, which steps 1 to 5 hand on. The runs are in static memory: 6 KiB would not fit the boot stack twice. *Built* | Yes |
| `core/mem/Buddy.swift` | The buddy algorithm, over any store of records. *Built* | Yes |
| `core/mem/Frames.swift` | Frame records, states, lists, the CPUs' caches of frames. *Built* | All but the kernel's own lists |
| `core/mem/PageTableWalker.swift` | Map, unmap, look up; generic over `PageTableLayout`. *Built* | Yes, on tables in ordinary memory |
| `core/mem/KernelSpace.swift` | The final table, mappings, stacks. *Built* | — |
| `core/mem/ShootDown.swift` | The protocol between CPUs, over a world. *Built*, without its model | Yes, in the checker |
| `core/mem/Zone.swift`, `Magazines.swift` | Zones, slabs, CPU caches, over a world. *Built*, without the model | Yes, in the checker |
| `core/mem/Allocate.swift` | The kernel's zones, `memory_allocate`, failures on a schedule. *Built* | — |

All of `core` is one Swift module, `Core`, in L3. The host build is a package, as for `foundation`.

## From boot to zones

1. **Clean the map.** The EFI memory map gives runs of RAM. Usable are conventional memory, and what the loader and boot services had. Taken out: the image and everything the loader put after it, ACPI's tables, the runtime services' memory, the dump area, what a devicetree reserves, and memory whose attributes say special-purpose, non-volatile or read-only. On amd64 nothing below 1 MiB is used, except two pages for starting CPUs. Those come from conventional memory only: they are written while the loader's page tables, which may be there too, are in use. Runs are sorted and joined, then rounded inwards to pages. Where the map overlaps itself, the more restrictive type wins. There is room for 256 runs after joining. If there are more, usable ones are left out, never a reservation.
2. **Build the final table**: the image in 4 KiB pages with its three protections; the direct map over all RAM, also the reserved part, with the largest pages that fit, except where it aliases the image; the frame records; the early console's registers in the slot kept for them. And the start table, whose user half has three or fewer pages of its own.
   - **Table pages come from a pool of 256 in `.bss`.** So every boot table reaches them, and no memory is taken from the map before the switch. They need not grow with the RAM: the frame records are mapped after the switch, with tables from what is left of the pool, and then from the runs. Only their root entries are made before, since the start table shares them. What is left goes to step 5.
   - The walker is generic over the layout, and over a *table memory*: where a new table page comes from, and how a table's physical address becomes a pointer. Before the switch that is the image's own offset, and afterwards the direct map.
   - The records' own memory comes from usable runs, right after the switch.
3. **Switch**, with L1's `table_switch`. Everything that the loader or the boot table mapped is gone. `console_moved`, and `BootInfo` is made again over the direct map.
4. **Fill in the frame records.**
5. **Give the frames** of all usable runs to the buddy lists.
6. **Start the zones.** Until now `memory_allocate` served from a small static area, because each `Late` needs memory. That area stays: what it gave out is never freed, and `memory_free` ignores its addresses.
7. **CPU caches** start for CPU 0, and for each other CPU before it is asked to start. A CPU without them goes to the zone directly.

Steps 1 to 5 take the result of the one before as a value, so they cannot run early.

## Frames

```swift
// [kernel] sketch: 48 bytes, checked at boot
struct FrameRecord: ~Copyable {
    let state: Atomic<UInt64>      // the kind in the low byte, then what belongs to the kind
    var next: UInt32, previous: UInt32     // frame numbers from directMapBase. All ones: none
    var owner: UInt64              // for a slab: its first free item, items in use. For a memory object's page: the object
    var page: UInt64               // and the page's number in it
    var firstMapping: UInt64, lastMapping: UInt64      // records of the page-table entries that name it
}

public enum FrameState { case absent, reserved, free(order: UInt8), kernel(FrameUse), slab(head: Bool), object(holds: UInt32) }
public enum FrameUse { case pageTable, stack, cpuArea, mapping, slab, cached, page }      // pageTable and cpuArea are zeroed
```

- **Records are touched only through a pointer**, in one type, `FrameTable`, and never through a borrowed `FrameRecord`. A plain field changed through a borrow loses its write ([`foundation`](foundation.md#what-the-experiment-showed)).
- The state is changed only by functions named after the change, `take(from:to:)`. Each is a compare-and-exchange, and a frame that is not in the state it should be in is a **panic with both states**. So freeing a frame twice is caught where it happens.
- The buddy lists have orders 0 to 12, 4 KiB to 16 MiB. There are records for every 16 MiB block that has any RAM in it, *absent* where there is none. So the buddy of any frame has a record.
- Frame numbers have 32 bits, so at most 16 TiB of RAM is used.
- A block is owned by a value:

```swift
public struct FrameBlock: ~Copyable {
    public let first: Address<Physical>
    public let order: UInt8
    @unsafe public init(adopting first: Address<Physical>, order: UInt8)     // from a page table, say
    deinit                                              // gives it back
    public consuming func leak() -> Address<Physical>
}
public func allocateFrames(order: UInt8, _ use: FrameUse) throws(Errno) -> FrameBlock
```

- Single frames go through a CPU cache of 64, filled and emptied 32 at a time.
- NUMA: the lists are an array by domain, and M1 has one domain. An allocation names none.

## Zones

```swift
// [kernel] sketch
public struct Zone: Sendable {                          // a handle: an index into a fixed table of 256
    public init(name: StaticString, size: Int, alignment: Int) throws(Errno)
    @unsafe public func allocate() -> UnsafeMutableRawPointer?
    @unsafe public func free(_ item: UnsafeMutableRawPointer)
}
```

The table owns each zone's state, so nothing that points to a zone can move. A zone never ends in M1. L4 and L5 use `Ref` and `Table`, not zones.

- **Slab**: a block of frames. Items below 4 KiB: the smallest block of at most 32 KiB in which 8 items fit and at most 1/8 is wasted. From 4 KiB on: one item for each block. If there is no such block, the smallest that holds one item. The bookkeeping is in the record of the first frame, and the other records name the first one. A free item holds the index of the next.
- **Magazine**: a count and room for 62 items, 512 bytes, from a zone that has no CPU caches and a lock rank of its own. A zone fills it to `min(62, 32 KiB / size)`. **Zones above 8 KiB have no CPU caches.** So one CPU holds at most 64 KiB in each zone.
- **For each CPU and zone**, two magazines: *loaded* and *previous*. This is the scheme of Bonwick and Adams (2001), which UMA's buckets also resemble. Behind them the zone keeps full and empty ones: at most two full ones for each CPU. What is above goes back to the slabs.

| Step | Allocate | Free | Interrupts |
|---|---|---|---|
| 1 | Take from *loaded* | Put into *loaded* | Masked |
| 2 | *Loaded* is empty and *previous* is not: swap them, take | *Loaded* is full and *previous* is not: swap them, put | Masked |
| 3 | Zone lock: exchange the empty one for a full one | Zone lock: exchange the full one for an empty one | Masked |
| 4 | No full one. Zone lock: take one item from a slab | No empty one. Allocate a magazine, give it to the zone, **begin again at 1** | On again between |
| 5 | No item. Get a block of frames and prepare a slab, with no lock. Add it to the zone, **begin again at 1** | No memory for a magazine. Zone lock: put the item into its slab. An empty slab goes back, except the last two | On again between |

- **After each stretch with interrupts on, nothing read before is used again**: not the CPU's number, not a magazine. That is what "begin again" means.
- **The masked part** covers reading the CPU's number and everything done with its magazines. Stock only stops preemption there, and so forbids allocation in interrupt handlers. Ours may be used from any code except an NMI, the panic path, and code that holds a lock of rank *zone* or later. The rank check finds the last. The cost is measured in M6, on the first boards, and noted here.
- **How it takes a lock without a context**: `foundation` gets `withInterruptsMasked { (masked: inout Masked) in … }`. It masks them itself, so it needs no proof from its caller, and `Masked` is a `Context` that stays on its CPU.
- **`memory_allocate(size, alignment)`** picks the smallest zone whose size and alignment are both enough. The sizes: 16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, then 4 to 64 KiB by powers of two. An item is aligned to the largest power of two that divides its size. Larger requests return nil: the caller should ask for a mapping. A debug build panics, because a `Late` or `Ref` of that size would fail for ever.
- **`memory_free` gets the size and the alignment**, so it finds the same zone. The C declaration changes. It always compares that with the frame record, as UMA does.
- **Counters** of allocations, frees and failures are for each CPU and zone. `vmstat -z` will add them up (M4).

## Mappings

```swift
// [kernel] sketch
public struct Mapping: ~Copyable {
    public static func memory<C: Context & ~Copyable>(pages: Int, _ context: inout C) throws(Errno) -> Mapping
    public static func device<C: Context & ~Copyable>(_ range: PhysicalRange, _ type: MemoryType, _ context: inout C) throws(Errno) -> Mapping
    public consuming func end(_ context: inout Sleepable)
    public consuming func leak()                        // for memory that a CPU may still use
    deinit          // a mistake: see below
}
public struct Stack: ~Copyable { … }        // the same, from a cache. `top` names it, and `@unsafe init(adopting top:)` makes it again
```

- **Address space** comes in slots of 32 KiB, from the same buddy code as frames. A request is rounded up to a power of two of slots. That wastes addresses and no memory. M1 uses 4 GiB of the region, whose records take 2 MiB, made at boot. The largest mapping is 1 GiB.
- **A device mapping of RAM is refused** with `EINVAL`, whatever its type: the direct map has the same page with another type, which arm64 forbids.
- A mapping has an unmapped page after it. A stack has its guard below instead.
- **A mapping is made** without a shoot-down: the entries were invalid before. `publish` is enough, and on riscv64 it reaches every hart.
- **A mapping is ended** in this order: clear the entries, shoot down, then give back frames and addresses. Nothing may be reused before every CPU has answered. The frames are found through the page table.
- **A mapping must be ended.** Ending waits, and a `deinit` has no context. Dropping one leaks it, with a message, and is a panic in a debug build. An object that owns a mapping has an ending of its own, as `foundation` says.
- The page-table lock is held only to add a table page. The entries belong to whoever owns the slots, and are written without a lock.
- **Stacks are reused**: `Stack.end` puts one into its CPU's cache of 8, still mapped, for the next thread. Only the ninth is unmapped.

## Shoot-down

A CPU that removes or restricts a mapping must be sure that no other CPU still uses it.

```swift
public func shootDown(_ range: PageRange, _ context: inout Sleepable)
```

**On every ISA**, first: the entries are cleared, then a sequentially consistent fence that the table walkers of other CPUs respect (`dsb ish` on arm64, `fence` on riscv64), then the set of CPUs that are on is read. Then:

| ISA | How |
|---|---|
| arm64 | `tlbi` for the inner shareable domain, `dsb ish`, `isb`. The hardware does the rest |
| riscv64 | SBI's `remote_sfence_vma`. The specification promises only that the request was sent. Stock relies on firmware that returns when it is done, and so do we. It works also on a CPU that has interrupts masked |
| amd64 | An interrupt to each CPU, by the protocol below |

L1 says which with a constant, `remoteInvalidation`, and has `invalidateOthers(range, cpus)` for the first two. So `core` has no `#if arch`. `CpuSet` and the map to the hardware's numbers are in `arch`, since `publish` on riscv64 needs them as well.

**Who may wait.** A CPU that waits holds no spin lock and has interrupts on. Otherwise two CPUs could wait for each other: the target spins on the lock with interrupts masked, and never answers. In stock this is an assertion. Here `inout Sleepable` says it: code in a spin lock or in an interrupt handler does not have one, so the call does not compile. A debug build still asserts it, for code that masked interrupts by hand.

**The thread is not preempted** from the reading of the set until the wait is over: `shootDown` runs inside `threads`' `withPinned`. The request is the CPU's, so another thread there must not use it. And a thread that stopped between setting a bit and sending the interrupt would leave everyone waiting.

**State**, for each CPU: a *request*, which is a range that only this CPU writes and `remaining`, the number of CPUs yet to answer; and *pending*, a set of CPUs that ask something of this one, in 4 words of 64 bits.

| Initiator, CPU *i*, pinned | Target, CPU *t*, in its interrupt handler |
|---|---|
| 1. Write the range and `remaining` into its request | |
| 2. For each target: set bit *i* in `pending[t]`, releasing. If that word was 0, send the interrupt | 1. Exchange each word of `pending[t]` with 0, acquiring |
| 3. Invalidate here | 2. For each bit *i*: read the request of *i*, invalidate |
| 4. Wait until `remaining` is 0, acquiring | 3. Subtract 1 from `remaining` of *i*, releasing. After that, do not touch the request |
| 5. Reuse the memory | |

- Two CPUs may be initiators at once. Each answers the other while it waits, because its interrupts are on.
- More than 32 pages: the target drops everything it has cached, global entries too.
- **A CPU that starts** does this in this order: its interrupt controller works; it sets its bit in the set of CPUs that are on; a sequentially consistent fence; it drops everything it has cached; it runs the target's handler once; it turns interrupts on. Between the bit and the last step it waits for nobody. Whoever changed a table either sees the bit and asks, or made the change before that flush. And an interrupt that was lost is made up for.
- **While the other CPUs are stopped**, by a panic or the debugger, they do not answer, and `shootDown` only works on this CPU. A CPU that goes on afterwards drops everything it has cached first.
- A wait of more than a second is reported, each second, with the names of the CPUs that are missing.

The set of CPUs that are on, and the interrupt between CPUs, are `threads`'.

Address spaces of programs, their tags, and which CPUs have used one: M2, with this protocol.

## Waiting for memory

- `allocate` never waits. It returns nil or throws `ENOMEM`, and the caller deals with it.
- `func allocateWaiting(_ zone: Zone, _ context: inout Sleepable) -> UnsafeMutableRawPointer` tries again every 10 ms, as `M_WAITOK` promises memory in the end. The path that frees wakes nobody, because it may run under any lock. When there is a page daemon, it will do the waking.
- M1 has nothing that reclaims memory, so a waiting thread can wait for ever. It says so on the console after 10 seconds.
- A thread that waits holds no spin lock, by its token. That it may hold a sleep lock which the freeing thread needs is the danger that stays. It becomes real with reclaim, in M3: a sleep lock that reclaim takes is then marked, and waiting for memory under one is refused by the lock check.

## Lock order

These are part of the one table in [`threads`](threads.md#lock-order), and are taken in this order: address space of the dynamic region, kernel page tables, zone, magazines' zone, frames.

- None is held during a shoot-down.
- The console comes after all of them, so a panic or a message may come from inside any.

## What a debug build adds

- A freed item is filled with `0xdeadc0de`, as stock does, and is checked when it is handed out again. So freeing an item twice, or using it after, is found. The first word does not count for the first of these: in a slab it is the link. Both are done with interrupts on.
- What an item has beyond the size that was asked for holds a known value, checked when it is freed.
- **Failure on a schedule**: `debug.kane.fail_allocation=n` makes the *n*-th allocation after the self-tests begin fail, and `every:n` each *n*-th. The self-tests run in a loop over *n* until a run reaches its end with nothing refused.

## Failures

| Failure | Result |
|---|---|
| No memory | nil or `ENOMEM`. Never a panic, once the boot is over |
| No memory during steps 1 to 7, or more than 256 table pages needed before the switch | Panic, with the numbers |
| The image lies beyond the direct map. On riscv64 the loader puts it there when the machine has more than 128 GiB | Panic. Above 256 GiB the entry code stops before there is a console. No board that we know of has as much |
| A frame freed twice or in a wrong state; an item freed to the wrong zone | Panic, with both states and the address |
| An item freed twice | Panic in a debug build. In a release build it is not noticed |
| No address space | `ENOMEM` |
| More zones than 256 | `ENOSPC` from `Zone.init` |
| More RAM than can be used | The rest is not used, and a message says how much |

## Tests

| Where | What |
|---|---|
| Host | Buddy: random allocation and freeing against a simple model, no block given twice, everything joins again at the end. Boot memory: maps of QEMU on each ISA, plus overlapping, unsorted, tiny and hostile ones. Walker: each layout, against a slow second walker; each range is mapped and unmapped with nothing left over |
| Checker | The two models below |
| Kernel, 4 CPUs, three ISAs | Each CPU allocates and frees items that other CPUs freed, with their contents checked. Mappings are made and ended on all CPUs at once, and a CPU that reads an ended one faults. The whole set again with failures on a schedule. At the end, every counter agrees and no frame is lost |

**Models.** The code that runs is the kernel's. `ShootDown`, `Zone`'s steps and `Magazines` are generic over a world, which the kernel and the checker each supply:

```swift
public protocol MemoryWorld: World {                    // words, locks, masking, interrupts: see threads
    func invalidateHere(_ range: PageRange)             // and all of it. The checker keeps a table of what each CPU has cached
    var remoteInvalidation: RemoteInvalidation { get }  // and invalidateOthers(range, cpus)
    func load(_ magazine: Magazine, _ word: Int) -> UInt64          // a place in a magazine, plain; its count is one too
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64)
}
```

What a magazine holds, and its count, are plain words of the world. So the checker can let an interrupt arrive between any two of them.

The checker's TLB is a set for each CPU: the model may add an entry to it at any moment while the page table has one, and fails if a CPU has one for memory that has been reused. More entries can only make a run fail, so each CPU is taken to have every entry that its walker could have read since its last invalidation.

An interrupt sent to a starting CPU is lost in the model until that CPU has run the handler once, which is worse than what the hardware does. The models do not show that the fence in the join is needed, nor cover memory running out, stopped CPUs, or more than 64 CPUs.

Each planted bug must be found:

| Model | Cases | Planted bugs |
|---|---|---|
| Shoot-down | Two initiators and a third CPU; two threads on one CPU; one initiator and a CPU that starts | Memory reused before the wait; the answer sent before invalidating; the bit set before the request is written; the interrupt sent before the bit is set; preemption allowed during the wait; the first fence left out; the starting CPU flushing before it sets its bit, or not running the handler; the wait with interrupts masked |
| CPU caches | Two CPUs sharing a zone, with an interrupt that allocates at any point; a thread that moves | Interrupts not masked; the CPU's number read before masking; a magazine put back twice; the swap done after the item is taken; a magazine used again after interrupts were on |

**What no test in M1 shows**: a missing barrier before arm64's or riscv64's invalidation, and a riscv64 hart that remembers an invalid entry. QEMU does neither. Those lines carry a comment, and wait for M6 and M9.

## Jobs

| Job | Files | Needs |
|---|---|---|
| Frames and zones | `BootMemory`, `Buddy`, `Frames`, `Zone`, `Magazines` | `kernel-layout`'s shared files |
| Tables and mappings | `PageTableWalker`, `KernelSpace`, `ShootDown` | The same, and one ISA's `PageTableLayout` to begin with |

The two meet at `FrameTable`, `FrameUse`, `allocateFrames`, `FrameBlock` and `MemoryWorld`, which are committed as declarations first. What `foundation` gains is committed before that ([list](threads.md#what-this-adds-elsewhere)).

## Left out

- Program address spaces, objects, faults, copy-on-write, large pages for programs: M2.
- Reclaim, shrinkers, swap; emptying other CPUs' caches when memory is short: M2 and M3.
- Device views and DMA: M3. Quarantined frames: M3, with leases.
- Memory added while running, and NUMA policy.

## What the owner decided

1. **Allocation works in interrupt handlers**, which stock does not allow, at the price of masking interrupts for a few dozen instructions. It removes a rule that the compiler could not check, since `Ref` and `Late` allocate without a context. *Recommended, and measured in M6.*
2. **Address space is rounded up to powers of two**, in 4 GiB to begin with. That is about 130,000 stacks. *Recommended.*

## What the first review changed

Fable found twelve errors and ten gaps. The largest: an initiator could be preempted, and its request used by another thread; a starting CPU could lose its only interrupt, after which nobody would ask it again; allocation had no legal way to take a lock; magazines could keep 16 MiB for each CPU; the console disappeared when the final table came on.

Three parts were taken out instead of repaired: mappings that ended by themselves later, waking a sleeper from the path that frees, and memory taken from the map before the switch.
