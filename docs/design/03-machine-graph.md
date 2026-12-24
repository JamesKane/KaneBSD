# 03 Machine graph

**Purpose.** Describe the whole machine as one typed graph, built once from firmware's description, before any driver runs. Every other layer asks the graph, and none reads ACPI or a devicetree.

## What it replaces

FreeBSD's `newbus` builds a tree of `device_t` by recursive probe and attach. It works well for buses that enumerate themselves. For a system-on-chip it has three costs:

- **Order is found, not declared.** A driver that needs a clock, a regulator or an interrupt parent from a provider that has not attached yet fails or must be delayed. The answer is a pass number (`BUS_PASS_*`) chosen by hand for each driver.
- **A tree has one parent.** A real block has a bus parent, an interrupt parent, a power domain, several clocks, a reset line, an IOMMU and a thermal zone. All but the first are looked up by each driver, with firmware-specific calls (`ofw_bus_*`, `acpi_*`).
- **Two description languages reach every driver.** A driver for a block that appears under both ACPI and a devicetree carries two attachments.

Here the dependencies are edges. The graph is complete, and checked, before the first driver starts.

## The graph

```swift
// [lib] sketch
struct Block {
    let id: BlockId
    let kind: BlockKind              // what it is: .nvme, .uart(.ns16550), .gpu(.maliCsf), ...
    let registers: RangeSlice        // into the graph's table of ranges. Some blocks have more than twenty
    let edges: EdgeRange             // into the graph's edge table
}

enum Edge {
    case bus(parent: BlockId, address: BusAddress)
    case interrupt(controller: BlockId, line: InterruptSpec)
    case island(IslandId)
    case performance(DomainId)
    case thermal(GroupId)
    case iommu(unit: BlockId, stream: UInt32)
    case memory(ViewId)              // how this block sees memory: offset, width, coherence
    case link(to: BlockId, role: LinkRole)   // PHY, panel, codec, companion
}
```

| Node kind | Examples |
|---|---|
| Block | A device with registers, or a function on an enumerable bus |
| Island | Something that can be powered: a domain, with its clocks, rails and resets ([04](04-power.md)) |
| Performance domain | Blocks whose speed is set together |
| Thermal group | Blocks that share a heat budget |
| Engine | A block that computes: a CPU cluster, a GPU, an NPU ([05](05-execution.md)) |
| Peer | Firmware the kernel talks to: SCMI, PSCI, SBI, an embedded controller, ACPI methods |

The graph is stored in flat tables indexed by small integers, not in linked objects. That suits an ownership-only kernel, and it makes the graph a value that host tests and the corrections tool can build and print.

## Building it

```text
 ACPI tables + AML ──┐
                     ├─► parse ─► raw description ─► corrections ─► resolve ─► graph
 devicetree blob ────┘                                  ▲              │
                                              table keyed by       reject cycles,
                                              machine identity     dangling edges
```

1. **Parse.** ACPI's fixed tables and its namespace, or the devicetree, become one neutral description. Both parsers are **lib** code with no `unsafe`: they take a byte span and return values or an error. They are fuzzed on the host ([14](14-verification.md)).
2. **Correct.** A table of corrections, keyed by machine identity (SMBIOS strings, the devicetree's root `compatible`, ACPI's OEM identifiers), edits the description. This is the only place a board's name appears.
3. **Resolve.** Every reference becomes an edge to an existing node. A reference to nothing and a dependency cycle are errors, reported together, and keep the blocks concerned from starting. Overlapping register ranges are reported only: real boards have them.
4. **Freeze.** The static part of the graph does not change after boot. Buses that enumerate at run time (PCI, USB) add blocks under their bridge through the same checks.

### ACPI

ACPI needs an interpreter for its bytecode. Charter D7 proposes our own, in Swift, in L2:

- it runs on the host as well, where it is compared with ACPICA on the same tables;
- its only route to hardware is a small set of typed operations (memory, I/O port, PCI configuration, embedded controller, SMBus), which L2 hands to it;
- a method that power management must call at run time (`_PS0`, `_ON`, `_DSM`) is reached through a **peer**, like any other firmware.

Tables from the target boards are kept as test data, so a parser change is checked against every machine we know.

### Devicetree

The flattened tree is parsed directly. A node's `compatible` list is matched against the block kinds we know. The property names of the published bindings are interface definitions and may be used freely.

### Corrections

Firmware is wrong often enough that being wrong is a normal input.

```swift
// [lib] sketch
enum Correction {
    case setCoherence(block: Match, DmaCoherence)
    case addEdge(block: Match, Edge)
    case removeBlock(Match)
    case replaceInterrupt(block: Match, InterruptSpec)
    case setQuirk(block: Match, Quirk)
}
```

Each correction names the machine, the fault, and how we know. FreeBSD keeps the same knowledge as quirk tables inside drivers and as `hint.*` settings. Collecting it puts one board's faults on one page.

## Starting drivers

A driver declares the block kinds it handles and what it needs. The graph already knows what each block needs, so:

- a driver starts when every provider on its block's edges is ready ([`machine-graph`](../lld/machine-graph.md#what-started-means) says what that means for each kind of edge);
- drivers with no path between them start concurrently;
- a provider that fails marks what depends on it as *blocked by* it, by name. Nothing waits on a timeout.

There are no pass numbers, and no driver asks "is my clock there yet".

## What userland sees

`devinfo(8)`, the `dev.` and `hw.bus` parts of the `sysctl` tree, device names such as `nvme0` and `pci0`, and the events that `devd` receives are all contract. They show FreeBSD's single-parent tree, with FreeBSD's names and unit numbers.

L6 renders that tree from the graph's bus edges ([13](13-contract.md)). The names come from a table that maps a block kind to FreeBSD's driver name, and unit numbers are given in FreeBSD's order. `hint.*` tunables that users set for real reasons, such as disabling a device, are honoured as corrections.

## Open questions

- How much of ACPI's bytecode do the target boards actually run? Measure on their tables before sizing the interpreter.
- Hot-plugged subtrees that bring their own description, such as a USB4 dock with PCI behind it.
- Unit numbers when our start order differs from FreeBSD's attach order. `nvme0` must be the same disk on both kernels.
