# LLD: `machine-graph`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Built.* M1. High-level design: [03 Machine graph](../design/03-machine-graph.md).

**Purpose.** Turn firmware's description into one table of blocks and one of edges, and say when a block may be started. M1 needs it for CPUs, interrupt controllers, timers and the console on QEMU. The shape must hold for the boards.

## What the experiment showed

Run on 2026-12-24 with QEMU's `virt` machines and Swift 6.4.4.

| Question | Answer |
|---|---|
| What describes each machine? | amd64: ACPI. riscv64, as `./kb` starts it: a devicetree. arm64: QEMU has both, and firmware passes ACPI on |
| How large? | The riscv64 tree has 12 KiB, for 4 CPUs. An arm64 board's has 100 to 200 KiB |
| Can L2 read bytes from firmware without `unsafe`? | **Yes.** `RawSpan.load(fromByteOffset:as:)` takes a byte order, and is safe for integers |
| Can L2 own a table without `unsafe`? | `UniqueArray` compiles, and **stops the kernel when there is no memory**, since `append` cannot fail. So `foundation` gets a `Table`, whose capacity is fixed when it is made, and whose making throws `ENOMEM`. It is made of pieces of at most 64 KiB, the most that `memory_allocate` gives |
| What do ACPI's fixed tables leave out? | On amd64, the UART's address and every PCI interrupt line. The first comes from the loader's settings, the second needs bytecode (M6) |

## Files

`machine/` is one module, `Machine`, in L2. It has no `unsafe`, and builds on the host.

| File | Contents |
|---|---|
| `Graph.swift` | Blocks, edges, lookups |
| `Description.swift` | The neutral form that both parsers write |
| `DeviceTree.swift` | The flattened tree: walking, `reg` and `ranges`, interrupts, `compatible` |
| `Acpi.swift` | `RSDP`, `XSDT`, `MADT`, `GTDT`, `MCFG`, `SPCR`, `HPET`, `FADT` |
| `Resolve.swift` | From description to graph, with all faults |
| `Corrections.swift` | The table, and the machine's identity |
| `Start.swift` | States, and the order |

## Reading firmware's memory

L2 is below the memory code, so it is handed a reader:

```swift
// [lib] sketch
public protocol FirmwareMemory: ~Copyable {
    @_lifetime(borrow self)
    borrowing func bytes(at: Address<Physical>, count: Int) -> RawSpan?     // nil: not in the memory map
}
```

- `image` implements it over the direct map, which also covers the memory that firmware keeps. Tests implement it over an array.
- **ACPI's root pointer** is `acpi.rsdp` in the loader's environment, on every ISA, as stock reads it. The tables are found by following addresses, so each address is checked by the reader, each length against the table's own header and a limit of 1 MiB, and each checksum. A bad table is left out and reported. A bad `XSDT` leaves no ACPI.
- **The devicetree** stays where the loader put it, and that memory is never given out. Blocks refer to their nodes for good. The largest accepted is 2 MiB.
- **Its reserved memory** is needed before the direct map exists. `DeviceTree.reservedMemory(in: RawSpan, _ body: (PhysicalRange, isUnmapped: Bool) -> Void) throws(Errno)` is therefore a function of its own, which needs only the bytes and no allocation, and which `kernel-memory`'s first step calls. It reads the header's reservation block, the root's `memreserve`, into which the loader moves that block, and the nodes under `/reserved-memory` that have a `reg`. Those with only a `size` are requests, and wait for a driver that needs one. A region marked `no-map` is reported as such, and is left out of the direct map too.

**All arithmetic on what firmware says is checked**: cell counts above 4 are refused, and sums and products that overflow are a fault. Swift would otherwise stop the kernel.

## The tables

```swift
// [lib] sketch
public struct BlockId: Equatable { let index: UInt16 }
public struct NameId { let index: UInt16 }                  // into one table of text. 0: none

public struct Block {
    public let kind: BlockKind
    let firstRange: UInt16, rangeCount: UInt8
    let firstEdge: UInt16, edgeCount: UInt16
    let isDisabled: Bool                    // firmware says so. It never starts
    let source: SourceReference             // node offset, or table and entry
}

public struct NamedRange { let range: RegisterRange; let name: NameId }
public enum RegisterRange { case memory(PhysicalRange), ports(UInt16, count: UInt16) }

public enum BlockKind: Equatable {
    case cpu(CpuDescription)
    case interruptController(InterruptControllerKind)   // .localApic, .ioApic, .gicV3, .gicIts, .riscvCpu, .plic, .aplic, .imsic
    case timer(TimerKind)                               // .localApic, .hpet, .armGeneric, .riscvSbi
    case uart(UartKind)                                 // .ns16550(stride, width), .pl011
    case pciHost
    case peer(PeerKind)                                 // .psci(smc or hvc), .sbi
    case bus
    case unknown                                        // kept, so that an edge to it exists
}

public struct Edge { let kind: EdgeKind; let to: BlockId; let index: UInt16; let name: NameId }
public enum EdgeKind {
    case bus                                            // the parent
    case interrupt(InterruptSpec)
    case messageInterrupts                              // from `msi-parent`. `msi-map` and ACPI's IORT: M3
    case startedBy                                      // a CPU, by a peer
    // island, performance, thermal, iommu, memory, link: with the milestones that use them
}

public struct InterruptSpec {
    let number: UInt32                      // the controller's own numbering
    let trigger: Trigger                    // .edgeRising, .edgeFalling, .edgeBoth, .levelHigh, .levelLow, .asIs
    let cells: InlineArray<4, UInt32>       // as firmware wrote them. All there is, if the controller is unknown
}

public struct CpuDescription {
    let hardwareId: UInt64                  // APIC id, MPIDR, hart id
    let canStart: Bool
    let firmwareId: UInt32                  // ACPI's processor UID
    let features: RiscvFeatures             // riscv64: from riscv,isa-extensions, or the older riscv,isa. Elsewhere the CPU says it itself
}
```

- **Edges are one flat table**, grouped by the block they start from, and within a block in the order of the source. `index` is the entry's position there. A PLIC's contexts are numbered by it, and an entry that names no interrupt is therefore kept, with the number -1. `name` comes from `interrupt-names` or `reg-names`. For ACPI the parser gives the names that the bindings use, so a driver sees one form.
- `graph.edges(of:)`, `graph.ranges(of:)` and `graph.dependents(of:)` return slices, the last through a sorted index. A slice is a table with a first index and a count. It is not a `Span`, since a `Table` is made of pieces.
- The size is known before anything is stored: a first pass counts, a second fills. Limits: 4,096 blocks, 16,384 edges, 8,192 ranges. The largest board tree we know has about 700 nodes. A description that has more is cut, with a fault.
- **After `resolve` the graph never changes.** What has started is in a table of its own. Buses found while running add their own tables, in M3, behind the same lookups.
- The description has the same tables with references not yet resolved: a phandle, an ACPI interrupt number, a path. Phandles are looked up through a sorted index. One that occurs twice is a fault, and the first counts.
- **The boot CPU** is the one whose hardware id L1 reads from the running CPU: the APIC id, `MPIDR_EL1`, or, on riscv64, the loader's record `MODINFOMD_BOOT_HARTID`. No description says it reliably. It becomes our CPU 0.
- Frequencies (`timebase-frequency`, the ARM timer's `clock-frequency`) are in the graph's `clocks`, with M1's few names. The clocks of devices come with M3.

## Reading a devicetree

- **Every node with a `compatible` becomes a block**, and so do `/cpus`' children. The first string we know in the list decides the kind. None known: `.unknown`. The root is a bus. A block's parent is the nearest ancestor that is a block.
- **A node is enabled** if its `status` is absent, `okay` or `ok`, and so is every ancestor's. Others, `reserved` among them, are kept as disabled blocks, so that edges to them exist.
- **`reg`** is read with the parent's `#address-cells` and `#size-cells`, which are not inherited from further up. Without them they are 2 and 1. It is translated by the `ranges` of each ancestor below the root. An empty `ranges` changes nothing. An ancestor below the root that has none ends it, and the block has no memory range: that is how a device on I²C looks.
- **`interrupts`** go to the `interrupt-parent` that the node or its nearest ancestor with that property names, or else to the nearest ancestor that is a controller, as stock looks for it. `interrupts-extended` names its own. The number of cells is the controller's. Each controller kind has one function from cells to `InterruptSpec`. A PCI host's `interrupt-map` waits for M3.
- `/chosen/stdout-path`, up to a `:`, marks the console's block, through `/aliases` if need be.
- Refused: a version below 16, or one that says it cannot be read as 17; sizes that do not fit; nesting deeper than 32; a structure that has no end.
- Properties that refer to clocks, power, resets and the rest are not read yet. A list of their names, with counts, is part of `report()`, so that a board shows what it will need.

## Reading ACPI

| Table | Gives |
|---|---|
| `MADT` | CPUs; local and I/O APICs with the overrides of the 16 old lines and the non-maskable ones; whether there are old 8259 controllers, which must be masked; GIC distributor, redistributors, also those given for each CPU, and ITS |
| `FADT` | On ARM64: PSCI, and whether by `smc` or `hvc`. On amd64: the power-management timer, to measure other clocks with |
| `GTDT` | The ARM timers' interrupts, each with its name. A zero is an absent one |
| `HPET`, `MCFG` | The timer; PCI's configuration space |
| `SPCR` | The console's UART, on every ISA |

- **ACPI gives no sizes** for a local APIC, an I/O APIC, an HPET or a GIC distributor. The parser has them as constants. How many lines an I/O APIC has is read from the device when it starts, so an interrupt goes to the one with the highest base that is not above its number.
- **A processor** that is not enabled is left out, unless it can come online later. Then it is a disabled block. An x2APIC entry and a local APIC entry for the same CPU are one CPU.
- **The console's UART**: `hw.uart.console` in the loader's environment, which the loader sets itself from `SPCR` or the firmware's console. Then `SPCR`. Then, on amd64, the port `0x3f8`.
- **Both present**: `kern.cfg.order` decides, as on stock's ARM64, with its default there: ACPI. On riscv64 only the devicetree is read in M1, since stock has no ACPI there to compare with.

## Corrections

```swift
struct MachineIdentity { let deviceTreeRoot: …, let acpiOem: …, let acpiTable: … }
let corrections: [N of (machine, Correction, why: StaticString)]    // a constant table, empty in M1
```

They are applied to the description, before `resolve`. Each that is applied is logged. One made for a test machine shows that the mechanism works. SMBIOS strings come with the first PC, in M6.

## Resolve

It reports **all** faults, not the first:

| Fault | What happens |
|---|---|
| A reference to nothing | The block stays, marked *described wrongly*, and cannot start |
| A cycle among edges that must start first | All blocks in it are marked so |
| Two memory ranges that overlap, where neither block contains the other as its bus | Logged. Real boards have such pairs, and M3's leases decide who may use the registers |
| The same CPU twice | The second is left out |
| The boot CPU is not described, no interrupt controller, no timer | Panic, with the list of faults |

These count for no cycle: an edge from a controller to itself, which is how a GIC's maintenance interrupt looks; an edge from a disabled block; and `bus` edges to a simple bus.

## What "started" means

```swift
public enum StartState { case described, disabled, wrong, waiting(on: BlockId), starting, started, failed(Errno), noDriver }
```

- **A block is *started* when its driver's `start` has returned, and every block with an edge to it may use it.** For a controller: its lines can be enabled. For a timer: it can be armed. For a UART: bytes come out.
- **A block may start when every block that its edges name is started**, with these exceptions:

| Edge to | Counts as |
|---|---|
| A simple bus, a CPU, or itself | Started |
| A **per-CPU** block (`.localApic`, `.riscvCpu`, `.armGeneric`, the GIC's CPU side) | Started when it is started on the boot CPU. Every other CPU starts its own as it arrives |
| A disabled block | Absent. A PLIC keeps a place for a context whose hart is off, and does not use it |
| A controller that is unknown or has no driver | The block starts **without that interrupt**. It is told so, and it is logged |

- A block whose provider failed is `waiting(on:)` that provider for good, and `report()` names it.
- States are a table beside the graph, one packed 32-bit atomic for each block. The faults are in a list of their own.
- `StartOrder` gives the blocks in an order that respects the edges, and by table order otherwise. So it is the same at each boot. Concurrent starting, leases and islands come with M3.

## From a block to running hardware

**M1's hardware is run by L1**: the interrupt controllers, timers and UARTs that a CPU needs before there can be drivers. [02](../design/02-arch-boot.md) puts them there. L1 knows nothing of the graph. It takes plain values, and `core/exec/Platform.swift`, which can see both, connects the two. So `drivers/` stays empty until M3, and M3's `Driver` ([08](../design/08-drivers.md)) is the only thing of that name.

```swift
// [kernel] sketch, in arch/. One implementation of each is built for an ISA, so nothing is called through a table
public protocol LocalInterrupts {                       // the CPU's own side: local APIC, GIC CPU interface, a hart with its PLIC context
    func startHere(_ context: inout some StaysPut & ~Copyable)      // on each CPU, the boot CPU first
    func claim() -> InterruptEvent                      // .line(n), .timer, .interCpu(kinds), .spurious
    func finish(_ event: InterruptEvent)
    func send(_ kinds: UInt8, to: HardwareId)           // bits. L1 gives them no meaning
    func sendStop(to: HardwareId)                       // an NMI on amd64
}
public protocol InterruptLines {                        // I/O APICs, GIC distributor, PLIC
    init(…) throws(Errno)                               // the mapped registers, and what the graph says
    func configure(_ line: UInt32, _ trigger: Trigger, to: HardwareId) throws(Errno)    // masked still
    func unmask(_ line: UInt32)
    func mask(_ line: UInt32)
}
public protocol EventTimer {                            // one for each CPU: TSC deadline or local APIC, ARM generic, SBI
    func startHere(_ context: inout some StaysPut & ~Copyable)
    func set(_ at: UInt64?)                             // in the counter's units
}
public protocol Counter { func read() -> UInt64; var frequency: UInt64 { get } }
public protocol ConsoleDevice { func write(_ bytes: Span<UInt8>); func readByte() -> UInt8? }   // the second for the debugger
public func startCpu(_ id: HardwareId) throws(Errno)            // at the start page: INIT and SIPI, PSCI, SBI. After the counter
public func usePsci(_ call: PsciCall)                   // smc or hvc, from the graph
```

- **Registers**: `Platform` makes a `Mapping.device` for each range and passes L1 its address. The volatile access is a C accessor, as everywhere in L1.
- **Handlers**: `Platform` has a table from line to handler, filled before the line is unmasked. M1 has one entry, the console's. The timer and the interrupts between CPUs have their own cases, and go to the functions that [`threads`](threads.md#between-cpus) names.
- **The ARM timer** is chosen as stock does: at EL2 with VHE the EL2 physical one, otherwise the virtual one. On riscv64 it is SBI's, or `Sstc` where the CPU has it.
- **amd64's counter** is the TSC. Its frequency comes from `CPUID` if it says so, and is otherwise measured against the HPET or the power-management timer.
- **UARTs keep the speed** that firmware set, so their clocks need not be known.
- The order at boot, on the boot CPU, before there is a scheduler: controllers, counter, timer, console. Nothing among them sleeps, and interrupts are still masked. An arriving CPU calls the two `startHere`.

## Failures

| Failure | Result |
|---|---|
| No description at all | Panic on the early console |
| More blocks, edges or ranges than the limits | The rest is left out, with a fault |
| No memory for the tables | Panic: it is boot |
| Hostile or damaged input | A fault or a refusal. Never a trap, never a loop without end |

## Tests

- **On the host**: QEMU's own descriptions for the three ISAs, kept in `tests/corpus/` with the command that made them, against expected graphs in text. A tree of each devicetree board that FreeBSD's sources compile from a BSD-licensed or dual-licensed source. Each fault above, in a small tree made for it.
- **Fuzzing on the host**: both parsers, with bytes changed in the files above, for one minute in `./kb test --long`, and for longer by hand. The first version of the parsers must survive an hour. *It did on 2026-12-24: 1.7 million cases in six runs of ten minutes, each with its own seed.*
- **The fuzzer writes correct ACPI checksums** over what it has changed, or it would test nothing but the checksum.
- **In the kernel**: the graph's text is compared with the expected one on each ISA. arm64 also runs with ACPI off, so that the devicetree is used there, and with QEMU's `virtualization=on`, which describes a maintenance interrupt. The console, controller and timer that run are those that the graph names.

## What building it settled

- `resolveMachine` does it all, and returns `Resolved`: the graph, the faults, the states and the order. Memory for the tables is asked for in two passes, and running out is `ENOMEM`.
- An entry of `ranges` is found by where the registers start, also when they run past its window, as stock does. A board needs it.
- An `RSDP` older than revision 2 is refused: it has no `XSDT`.
- Versions 1 and 2 of the GIC are `.unknown`.
- riscv64's firmware and its timer have no node, so the parser adds both. A hart without `mmu-type` cannot be started.
- `hw.uart.console` counts on a machine with a devicetree too, before `stdout-path`.
- Edges to a disabled block, to a CPU, or to the interrupts of an unknown controller hold nothing up, and count for no cycle.
- An interrupt line of the PC that firmware overrides without giving its polarity or trigger is taken for rising edges. ACPI's own line is an exception to that, which M6 has to add with ACPI's events.
- The settings and the devicetree are passed as `RawSpan`, and an empty one means that there is none. An optional span that the kernel hands on makes code that counts references.
- `Platform` drops what is sent to a CPU that has not run `startHere`. An NMI to an amd64 CPU without vectors would reset the machine.
- 20,000 interrupts of one line within a second are a storm, and the line is masked. So is a line that nobody has, at its first interrupt.
- A stop is an NMI on amd64. On arm64 and riscv64 it is an ordinary interrupt, so a CPU that masks interrupts stops only afterwards. The interrupt handler gets the trap's frame for it.
- Firmware's tables are read through the direct map. One that lies outside of RAM is mapped for good.
- Not tested, because QEMU has none: more than one range of GIC redistributors, redistributors with virtual LPIs, a 16550 in memory with wide registers, non-maskable lines that fire, and every barrier.
- The corpus has two boards. Every other one in FreeBSD's sources includes a file that is under the GPL alone.

## Jobs

| Job | Files |
|---|---|
| The graph | All of `machine/`. It needs only `Table` and `Address` from `foundation`, so it can be built and tested before anything else of M1. `Table` is written with it |
| Controllers, timers, UARTs | `arch/Hardware.swift` (the protocols, committed first), `arch/{LocalApic,IoApic,Gic,Plic,ArmTimer,Sbi,Uart}.swift`, `core/exec/Platform.swift` |

## Left out

- ACPI bytecode, SMBIOS: M6. ACPI on RISC-V: M9, with the first board that has only that. PCI and USB: M3. Islands, performance, thermal, memory views: M3 to M7.
- What `devinfo` shows: M4. The graph keeps each block's source, from which names can be made.

## What the owner decided

**Faults do not stop the boot** unless the machine cannot run without the block. A board with one wrong node then still comes up, and says what is wrong. *Recommended.*

## What the first review changed

Fable found six errors and eleven gaps, most of them by reading the boards' own devicetrees. The largest: devices directly under the root lost their registers; a GIC whose maintenance interrupt names itself counted as a cycle; a PLIC that names a disabled hart could not start; four register ranges were too few; and the interfaces of controllers and timers were nowhere.
