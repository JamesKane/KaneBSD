# KaneBSD

*KaneBSD is a working title.*

A FreeBSD-compatible kernel in Embedded Swift, BSD-2-Clause, for 64-bit UEFI machines. FreeBSD's userland gets what a stock FreeBSD kernel gives it. The inside is redesigned around types that make illegal states hard to write, and around the fact that a modern machine is a set of different processors sharing memory, power and heat.

**Status: M0, the foundations, and M1, the core kernel, are done. M2, the first program, is being built.** On amd64, arm64 and riscv64, FreeBSD's own `loader.efi` starts the kernel in QEMU. It runs its own threads on 4 CPUs, unpacks a root file system in memory, runs test programs that must write what they write on stock, and halts. FreeBSD's own `/rescue/sh` starts, and stops at the first call that is not built yet. The charter, the architecture and seventeen high-level designs are drafts for review.

## Read in this order

1. [Charter](docs/charter.md): mission, the userland guarantee, supported machines, what is removed, licence, proposed decisions
2. [Architecture](docs/architecture.md): the layer cake, the rules between layers, and three walk-throughs
3. [Roadmap](docs/roadmap.md): milestones, parallel tracks, and which low-level designs come before code
4. High-level designs, one for each part of the cake:

| Layer | Design |
|---|---|
| Foundation | [01 Type discipline in Embedded Swift](docs/design/01-types.md) |
| L1 | [02 Ports and boot](docs/design/02-arch-boot.md) |
| L2 | [03 Machine graph](docs/design/03-machine-graph.md) |
| L3 | [04 Power](docs/design/04-power.md) |
| L3 | [05 Execution](docs/design/05-execution.md) |
| L3 | [06 Memory](docs/design/06-memory.md) |
| L3 | [07 Leases and lifetimes](docs/design/07-lifetimes.md) |
| L4 | [08 Drivers](docs/design/08-drivers.md) |
| L4–L5 | [09 GPU, NPU, display and media](docs/design/09-accelerators.md) |
| L5 | [10 Processes and security](docs/design/10-process-security.md) |
| L5 | [11 Files and storage](docs/design/11-storage.md) |
| L5 | [12 Networking](docs/design/12-network.md) |
| L6 | [13 FreeBSD contract](docs/design/13-contract.md) |
| L6 | [16 Darwin contract](docs/design/16-darwin-contract.md), a proposal |
| Across | [14 Verification](docs/design/14-verification.md) |
| L4 | [15 Kernel modules and foreign C code](docs/design/15-modules.md) |
| Above | [17 The desktop](docs/design/17-desktop.md), a project beside the kernel |

## Build

It needs [swiftly](https://www.swift.org/install/) with the Swift that `.swift-version` names, CMake 3.29 or later, and Ninja. To boot it, also Clang and LLD in `/usr/bin`, Python 3, QEMU for the three ISAs, their EDK2 firmware in `/usr/share/edk2`, and `../freebsd-src` at the revision that `.freebsd-revision` names.

```sh
swiftly install      # once: the pinned Swift
./kb build           # the kernel, for amd64, arm64 and riscv64, into build/<isa>/
./kb boot            # build it and boot it in QEMU, through FreeBSD's loader
./kb oracle          # build stock FreeBSD, and run a script on it
./kb compare         # run a script on stock and on our kernel, and compare
./kb measure         # trace what stock FreeBSD's programs ask of it, into docs/contract/
./kb abi             # import FreeBSD's headers again, and generate from them
./kb test            # the tools, the foundation, the build checks, the compiler probes and a boot
```

The first boot builds FreeBSD's loader from source, at about 7 minutes for each ISA. The first `oracle` or `compare` builds the whole system, about 30 minutes and 16 GB for all three. `./kb help` lists the rest.

## Sources

| Source | Use |
|---|---|
| `../freebsd-src` (`main`, `4ae5cb639ea4`, 16.0-CURRENT) | The contract, the algorithms, and BSD-licensed code to port. Never written to |
| `../freebsd-bugs` | Faults found in FreeBSD along the way |
| `../rust-to-swift-idioms` | How to write a kernel in Embedded Swift: guide, compiler probes, proposals |
| `../VectraOS` | A working Embedded Swift kernel on the same three ISAs: build rules, link checks, toolchain pitfalls |
| `../AbyssBSD-v2` | The direction for graphics, and a permissive source to port from: a native DRM core and native GPU and display drivers, with no LinuxKPI |
| `../chinese-wall/specs` | Hardware facts for the target boards, where no permissive source has them |

## Licence

BSD-2-Clause for the project and its new code ([LICENSE](LICENSE)). Files derived from other work keep their authors' copyright lines and licence.
