# 08 Drivers

**Purpose.** Say what a driver is, what it may touch, and how FreeBSD's driver knowledge is brought across.

## What it replaces

A FreeBSD driver is a `newbus` driver: a method table with probe, attach and detach, a softc, and calls into `bus_space`, `bus_dma`, the interrupt code, and whichever of the clock, regulator and reset frameworks it needs. It finds its own resources, with firmware-specific calls where the description is ACPI or a devicetree. It is trusted with everything: any address, any register at any time, any lock order.

A driver here is given exactly what its block's edges in the machine graph say it has, and cannot reach anything else.

## The shape of a driver

```swift
// [kernel] sketch
enum NvmeDriver: Driver {
    static var matches: MatchList { MatchList(.pciClass(0x01, 0x08, 0x02)) }   // no array literal

    static func start(_ lease: consuming Lease, _ inputs: borrowing Inputs,
                      _ sleepable: borrowing Sleepable) throws(Errno) -> Started {
        let grant = try lease.registers(NvmeRegisters.self)
        let hold = try inputs.island.hold(sleepable)
        // reset, identify, create queues ...
        let disk = try lease.publishDisk(geometry, NvmeDriver.diskTable)
        return Started(lease, state)
    }

    static func stop(_ state: borrowing State, deadline: Deadline) { /* step 2 of the ending */ }
}
```

| A driver may | A driver may not |
|---|---|
| Use the registers, interrupts and memory view its lease grants | Name an address, a port or an interrupt number of its own |
| Reach registers through a powered handle ([04](04-power.md)) | Touch a register without one |
| Declare a method table for the service it offers: a disk, a network interface, an engine | Call into a service above it |
| Read parameters and quirks from its inputs | Read ACPI, a devicetree, or a board name |
| Contain logic | Contain `unsafe`. The ceiling for a driver module is zero ([01](01-types.md)) |

A driver is one Swift module. It is given the driver interface of L3 and the service interfaces it implements, and no other module's interface.

## Register blocks

Registers are described once, as data, and used through typed accessors.

```swift
// [kernel] sketch
struct NvmeRegisters: RegisterBlock {
    static let size = 0x1000
    var capabilities: ReadOnly<UInt64>  { at(0x00) }
    var configuration: ReadWrite<UInt32> { at(0x14) }
    var status: ReadOnly<UInt32>        { at(0x1c) }
    func doorbell(_ queue: Int, stride: Int) -> WriteOnly<UInt32> { at(0x1000 + queue * stride) }
}
```

- Access direction is in the type: a write to a read-only register does not compile.
- Offsets are checked against the granted range when the block is made, not on each access.
- The volatile access itself is in the foundation, in one place ([01](01-types.md)). A driver never sees a pointer.
- Bit fields are typed too, as `BitFlags` or as small enums parsed from the raw value.

Where a register layout comes from a spec in `../chinese-wall/specs`, the block's header names the spec and its section.

## Buses

| Bus | Enumerated by | Notes |
|---|---|---|
| PCI and PCIe | The bus driver, at run time | Bridges, MSI and MSI-X, hot-plug, SR-IOV later. `pciconf(8)` and `/dev/pci` are contract |
| USB | The host controller driver | xHCI first. The device-side interface that `usbconfig` and `libusb` use is contract |
| Platform blocks | The machine graph | Whatever ACPI or the devicetree described |
| I²C, SPI, GPIO, MDIO, SDIO | The graph, or the bus driver | Small buses share one interface shape: a transfer is a value |
| virtio | PCI or platform | The first drivers written, as QEMU has them on all three ISAs |
| USB4 | A connection manager | Tunnels create PCI and DisplayPort links at run time |

A bus driver adds blocks to the graph under its own block, through the same checks as boot-time blocks ([03](03-machine-graph.md)). There is no second device model for hot-plugged hardware.

## Service interfaces

A driver offers its device to a service through that service's method table. Each is defined by the service, and is what an ending revokes ([07](07-lifetimes.md)).

| Device | Interface | Defined in |
|---|---|---|
| Disk | Submit a request; report geometry and features | [11](11-storage.md) |
| Network interface | Transmit, configure, report capabilities and statistics | [12](12-network.md) |
| Engine | Submit work, bind a context, report a fence | [05](05-execution.md), [09](09-accelerators.md) |
| Character device | Open, read, write, ioctl, poll, map | [13](13-contract.md) |
| Sensor, actuator, peer | Read a value; apply a setting | [04](04-power.md) |
| Console, terminal | Bytes in and out | [10](10-process-security.md) |

FreeBSD has helper frameworks between a driver and its service: CAM for storage transports, `iflib` for network drivers, `miibus` for PHYs, `sdhci`, `usb`. We keep the ones that hold real protocol knowledge (SCSI and ATA command sets, PHY management, the SD protocol) as libraries a driver calls. We do not keep a framework that exists mainly to manage attach order or lifetimes, because [03](03-machine-graph.md) and [07](07-lifetimes.md) do that.

## Bringing FreeBSD's drivers across

FreeBSD's drivers are the first source for every device we support: BSD-licensed, tested on real hardware, and full of recorded hardware facts. Porting one is a translation of knowledge into a different structure, not a transliteration.

| In the FreeBSD driver | Becomes |
|---|---|
| Register offsets, bit definitions, command formats | A register block and typed enums. Often the largest part, and nearly mechanical |
| Initialisation and reset sequences, delays, workarounds | The driver's logic, kept in order, each workaround with its original comment's substance and its source |
| Resource lookup, clock and regulator calls, attach ordering | Deleted. The graph and the lease provide them |
| Detach and its drains | Reduced to `stop` |
| `sysctl` nodes under `dev.<name>.<unit>` | Typed properties the driver declares. L6 renders them under FreeBSD's names ([13](13-contract.md)) |
| Quirk tables keyed by device identity | Kept, as data the driver reads from its inputs |
| ioctls | The service's interface where it is generic, the driver's own typed table where it is not |

A file that follows a FreeBSD source keeps that file's copyright lines and licence, and names the path and commit (charter, "Licence and provenance"). A driver written from a spec or a public document is new code and says which.

Some FreeBSD drivers sit in `sys/contrib` under other licences. Each file's header is checked before it is read.

## Order of work

1. **QEMU:** virtio block, network, console and entropy; PCI; the UARTs; the interrupt controllers and timers of [02](02-arch-boot.md).
2. **First metal:** NVMe, xHCI and USB storage and keyboards, AHCI, the boards' Ethernet (Realtek, and the Synopsys-based ones), SD and eMMC.
3. **Boards:** each target board's clocks, resets, pins, power peers and sensors, as recipes for [04](04-power.md).
4. **Engines:** [09](09-accelerators.md).

## Testing a driver

- **On the host:** register sequences against a recorded or modelled device. The driver is generic over a register "world" for this.
- **On QEMU:** against the device model, and by reading back with the stock kernel what ours wrote.
- **Ending:** detach under load, with an empty ledger required ([07](07-lifetimes.md)).
- **Faults:** allocation failure at every point of `start`; a device that stops answering.
- **On the board:** what only real hardware shows, recorded in the board's notes.

## Open questions

- How much of CAM is contract? `camcontrol` and the pass-through device reach deep into it ([11](11-storage.md)).
- Firmware loading: FreeBSD's `firmware(9)` finds images as modules or files. Files only is simpler and is proposed.
- Whether one module for each driver is too fine for build times, given whole-module compilation.
- Wireless: `net80211` is large and its drivers are many. Which chip is first decides much ([12](12-network.md)).
