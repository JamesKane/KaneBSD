# 07 Leases and lifetimes

**Purpose.** Say who may reach a device, and what happens, in what order, when that ends. Every ending uses the same path: detach, unplug, a device that stops answering, power failure of a parent, shutdown.

## The problem

A device can be reached in many ways at once: registers mapped in the kernel, registers mapped in a program, an interrupt handler, timers, queued work, DMA mappings, open descriptors, mounted filesystems, network interfaces, requests in flight. Detach has to end all of them, in an order that leaves no route alive after what it depends on is gone.

FreeBSD handles each route separately, and the knowledge is spread: `destroy_dev` waits for threads inside a character device's methods, `callout_drain` waits for timers, `taskqueue_drain` for tasks, `bus_teardown_intr` for handlers, `if_detach` for network interfaces. Each driver's detach routine calls the right ones in the right order. A driver that forgets one works until the day the device is unplugged.

GEOM is the exception, and the model. When a disk goes away, its provider is **orphaned**: consumers are told, new requests fail, requests in flight finish, and the geom **withers** when the last reference drops. That sequence is written once and every disk class gets it.

Here the same idea covers every route to every device.

## The lease

A driver instance holds one **lease** on its block. Everything that can reach the device is made *from* the lease, and is entered in the lease's ledger.

```swift
// [kernel] sketch
struct Lease: ~Copyable {
    func registers<B: RegisterBlock>(_: B.Type) throws(Errno) -> RegisterGrant<B>
    func interrupt(_ line: InterruptEdge, _ handler: InterruptTable) throws(Errno) -> InterruptGrant
    func timer(_ fire: TimerFunction, context: UInt) -> TimerGrant
    func work(_ run: WorkFunction, context: UInt) -> WorkGrant
    func mapForDevice(_ buffer: borrowing Buffer, direction: DmaDirection,
                      _: inout Sleepable) throws(Errno) -> DmaMapping
    func publish(_ node: DeviceNode) throws(Errno) -> NodeGrant       // a /dev entry
    // and one for each service interface: a disk, a network interface, an engine
}
```

Each grant is `~Copyable`. A driver can end one early by consuming it. It cannot keep one past the lease, because the lease's ending revokes whatever is still in the ledger.

## The ending

Every ending, whatever caused it, runs these steps in this order:

| # | Step | Effect |
|---|---|---|
| 1 | **Close the gate** | New entries from above are refused: opens, requests, ioctls, submissions. Callers get `ENXIO` |
| 2 | **Tell the driver** | Its stop function runs, with a deadline. It may finish or cancel what it has queued |
| 3 | **Drain above** | Requests in flight complete or are failed. Sleeping callers are woken with an error |
| 4 | **Revoke program access** | Register and buffer mappings in programs are removed on every CPU. A later touch faults, and gets a signal or a dead page, as the service decided when it made the mapping |
| 5 | **Stop events** | Interrupts are masked and running handlers are waited for. Timers and work items are cancelled and waited for |
| 6 | **Cut the device off** | Bus mastering is disabled and the IOMMU domain is removed, where they exist |
| 7 | **Settle memory** | DMA mappings are ended. Frames go back, or into quarantine if the device may still write to them ([06](06-memory.md)) |
| 8 | **Drop power** | The last hold is released. The island falls or stays for another holder ([04](04-power.md)) |
| 9 | **Close the ledger** | It must be empty. An entry left over is a bug, reported by name |

The driver writes step 2 only. Everything else is the lease's work, and so cannot be forgotten or reordered.

### When the driver does not cooperate

Step 2 has a deadline. If the driver's stop function does not return, or the device does not answer, the ending carries on **without** it: steps 3 to 9 need nothing from the driver or the device. What cannot be proven safe is kept back: frames stay quarantined, and an island that something still holds becomes `pinned`, with the holder named in the log.

This is what makes a hung device survivable. It is also what makes a surprise unplug the same code as an orderly detach. Unplug only starts at step 1 with the knowledge that the device will not answer.

## The gate

Step 1 and step 3 need a way for every entry from above to be counted, and to be refused once closing starts, at a cost that the hot path can bear.

```swift
// [kernel] sketch
try gate.enter { live in         // throws ENXIO once the gate is closing
    // the device and its driver state are guaranteed to exist here
}
```

- Entering is a per-CPU counter update: no shared cache line, no lock.
- Closing sets a flag, then waits until every CPU's count has drained.
- The value passed to the closure cannot escape it ([01](01-types.md)). A reference to driver state cannot be kept past the gate.

FreeBSD's `dev_refthread` for character devices and its epoch-based interface references are instances of this for one device kind each. This is one mechanism for all of them.

## What services build on it

| Service | Its ending, on top of the lease's |
|---|---|
| Storage ([11](11-storage.md)) | GEOM's orphan and wither, as userland sees them: the provider disappears from `geom` listings, consumers get `ENXIO`, a mounted filesystem is forcibly unmounted or left failing, as stock does |
| Network ([12](12-network.md)) | The interface leaves its groups, routes and addresses are withdrawn, and routing messages announce the departure in stock's order |
| Character devices ([13](13-contract.md)) | Open descriptors stay valid as numbers and fail with `ENXIO`. `devd` gets its detach event |
| Engines ([09](09-accelerators.md)) | Pending fences are failed, not left pending for ever. Contexts are marked lost |
| Passthrough to a virtual machine | The lease moves to the hypervisor by the same ending, then a new lease begins |

## Descriptors, jails and revocation

The same shape applies above devices, wherever FreeBSD revokes access: `revoke(2)` on a terminal, a jail being removed, a forced unmount, a kernel module being unloaded. Each is a gate closing, followed by a drain. The services use the same primitive and do not write their own. Vnodes are the exception: their own lock is the gate, since every operation takes it anyway ([`vnode-layer`](../lld/vnode-layer.md#death)).

## Verification

The gate, the ledger and the ending order are small concurrent algorithms. They are **lib** code over a "world" protocol, and the model checker runs every interleaving of entering, closing and unplugging, with planted bugs it must find ([14](14-verification.md)). A driver test unbinds the device under load and requires an empty ledger.

## Open questions

- The deadline for step 2: one value, or per device kind?
- A quarantined frame comes back only on a device reset or a power cycle of its island. What if neither is possible on a board without an IOMMU?
- Mappings in programs in step 4: which service wants a signal and which a dead page. FreeBSD's behaviour for each device kind must be measured first.
- How detach of a disk under a mounted root is reported. It cannot be made to work, only made clear.
