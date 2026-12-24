# 04 Power

**Purpose.** Own everything that makes hardware run, at what speed, and within what heat. This is the part of KaneBSD that differs most from FreeBSD.

## What it replaces

FreeBSD has separate frameworks for clocks (`sys/dev/clk`), regulators (`sys/dev/regulator`), resets (`sys/dev/hwreset`) and CPU frequency (`cpufreq(4)`), plus ACPI's device and sleep states. Each has its own lookup, its own counts and its own locking. A driver joins them by hand, in the right order, in its attach routine, and usually leaves everything on until detach. There is no general way to power a device down while it is idle, and no single place that knows what shares a heat budget.

Because FreeBSD has little here, userland expects little. That leaves this design freer than any other.

## Three concepts

| Concept | Question it answers | Example |
|---|---|---|
| **Island** | Can this block be touched? | A GPU: a firmware power domain, clocks, a reset pulse, a gating bit |
| **Performance domain** | How fast does it run? | A CPU cluster, or a GPU's operating points |
| **Thermal group** | How much heat may these produce together? | Mac Pro 6,1: one CPU and two GPUs on one heatsink and one fan |

They are separate because their boundaries differ. One engine can span several power domains and one performance domain.

## Islands

An island is an ordered recipe and a state. Drivers never see the recipe.

```swift
// [kernel] sketch
struct Island {
    let needs: IslandList             // must be on first
    let recipe: StepList              // up in order, down in reverse
    let authority: Authority
    // state: IslandState, of 01, guarded by the island's lock
}

enum Step {
    case domain(peer: PeerId, number: UInt32)
    case rail(RailId, microvolts: ClosedRange<UInt32>)
    case clock(ClockId, hertz: UInt64?)
    case reset(ResetId, ResetAction)
    case set(RegisterRef, BitUpdate)
    case settle(microseconds: UInt32)
    case method(peer: PeerId, MethodId)     // an ACPI method such as _PS0
}

enum Authority { case kernel, firmware, firmwareWithRequests }
```

A step shared by two islands, such as one clock feeding both, is counted at the step. Order and sharing are each handled once. The recipe comes from the machine graph ([03](03-machine-graph.md)), so a board's quirk is a correction, not driver code.

### Access requires power

```swift
// [kernel] sketch
try island.withPower(sleepable) { live in       // live: borrowing Live<Gpu>
    live.registers.doorbell.write(1)            // registers are reachable only through Live
}

let hold = try island.hold(sleepable)           // PowerHold: ~Copyable, for a busy period
// ... work is queued; interrupts arrive ...
hold.release()                                  // consuming; the idle timer starts
```

`Live<Block>` is the kernel's only route to a block's registers. It cannot be copied, and it cannot escape the scope that made it, so it cannot be used after power falls. It is made from the driver's [lease](07-lifetimes.md), so it cannot be used after the device is gone either.

| Question | Answer |
|---|---|
| What does it cost? | One counter update for each *busy period*, not for each register access. A driver keeps a hold while work is queued |
| Interrupt handlers? | The line is masked and drained before the island falls. A handler running is proof of power, and it receives a borrowed `Live` |
| A block that cannot be turned off? | Its island has an empty recipe. The code is the same and the cost is zero |
| Programs with registers mapped? | Their mappings are removed on every CPU before the first power-down step, and filled again on the next touch ([07](07-lifetimes.md)) |
| A holder never lets go? | The island stays on. If its lease is being ended, the state becomes `pinned` and the log names the holder |
| When does it switch off? | After the last hold is released, plus an idle delay from the island's measured break-even time |
| A step fails? | The steps already taken are undone in reverse. The state becomes `failed`, with the step and the errno, and every waiter gets the error |

Powering up can sleep, so it needs a `Sleepable` token ([05](05-execution.md)). Code that cannot sleep must already hold power, and its types say so.

## Performance domains

A performance domain has a table of operating points and one current ceiling.

- **Inputs:** demand from the engines in it ([05](05-execution.md)), the ceiling from its thermal group, and limits a user sets.
- **Output:** one operating point, applied by an actuator: a firmware peer (SCMI, ACPI's CPPC, SBI), or a clock and a rail driven by the kernel in a safe order.
- **For CPUs** the choice also feeds back as capacity, so placement knows a throttled cluster is slower.

## Thermal groups

A thermal group is a set of sensors, a set of heat producers, and a budget.

1. Sensors are read on a schedule that tightens as temperature nears a trip point.
2. A controller turns temperature into a power budget for the group.
3. The budget is divided between the group's performance domains by current demand and by policy weights. It is not left to whichever driver reacts first.
4. Fans and other active cooling are actuators of the group, not devices with their own policy.
5. A critical trip orders shutdown from the thermal path itself. It does not depend on any driver responding.

On the Mac Pro 6,1 this is the whole point: three large heat sources, one fan, and a controller that expects the operating system to manage it.

## Firmware peers

Much of power is not ours to do directly. A **peer** is a typed channel to firmware: SCMI over a mailbox, ACPI methods, PSCI, SBI, RPMh, an embedded controller. Power defines the actuator interface, as a method table ([01](01-types.md)). A peer driver in L4 implements it and registers.

Every reply from a peer is parsed and range-checked. A peer that times out or answers nonsense moves the affected islands to `failed`. It cannot leave them in an unknown state.

## System sleep and shutdown

Suspend, resume, reboot and power-off are the same machinery run over the whole graph: every lease is quiesced in dependency order, every island falls, and the last step is a firmware call. `reboot(2)`, `shutdown(8)`, and ACPI's sleep states as `acpiconf` and `hw.acpi.*` show them, behave as on stock.

## What userland sees

| Interface | Treatment |
|---|---|
| `dev.cpu.N.freq`, `freq_levels`, `cx_*`, and `powerd(8)` driving them | Rendered from CPU performance domains. A request from `powerd` becomes a user limit, not a direct setting |
| `hw.acpi.*`, `acpiconf`, `/dev/acpi` ioctls | Rendered from the graph and from system sleep |
| `hw.acpi.thermal.*`, `dev.cpu.N.temperature` and other sensor nodes | Rendered from thermal groups |
| Battery and AC state, and the `devd` events for them | From the peers that report them |
| Clock, regulator and reset trees under `hw.` | Not rendered until something is found that reads them |

Our own state (islands, holds, budgets) is published under a new `sysctl` branch of its own, so it cannot collide with a FreeBSD name.

## Open questions

- The break-even time of each island must be measured on the board. What is the default before it has been?
- How `powerd`'s requests and our policy interact when both are active.
- Idle states of CPUs are islands in principle. Is the cost of treating them so acceptable on the idle path?
