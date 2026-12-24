# 13 The FreeBSD contract

**Purpose.** Define what "userland gets the same guarantees as from a stock kernel" covers, and build the one layer that knows FreeBSD's formats.

## What the contract is

Everything a program can observe. On FreeBSD that is much more than system calls, and differently shaped than on other systems: there is little in `/proc` and nothing like `/sys`. Instead there is **`sysctl`**, a typed tree of several thousand values, many of them whole structures, and **`ioctl`** on device nodes.

| Surface | Size and shape | Source of truth |
|---|---|---|
| **System calls** | `syscalls.master` has 562 numbered entries, up to number 607. 135 of them are compatibility, obsolete or unused | `sys/kern/syscalls.master` |
| **`sysctl`** | A tree of named, typed nodes. Many return structures: `kinfo_proc`, `kinfo_file`, `xinpcb`, `xvnode`, `vmtotal`, interface and route dumps. The tree describes itself (names, types, descriptions) | The declarations spread through `sys/`, and the structures in its headers |
| **Device nodes and `ioctl`** | `/dev` entries with FreeBSD's names, modes and owners; each with its own ioctl set and structures | Each driver's header under `sys/sys` and `sys/dev` |
| **Descriptors and events** | `kqueue` with its filters, `poll`, `select`, `aio`, process descriptors, `eventfd`, `timerfd`, POSIX and SysV IPC | Headers and manual pages |
| **Process start** | ELF loading, the auxiliary vector, the stack layout, the shared page with its signal trampoline and time-keeping data | `sys/kern/imgact_elf.c`, `sys/sys/vdso.h`, each port |
| **Signals and traps** | The signal frame, `siginfo` contents, `ucontext`, what a fault reports | Each port's headers |
| **Network configuration** | Socket ioctls, routing sockets, netlink, `nvlist`-carrying ioctls such as `pf`'s | [12](12-network.md) |
| **Kernel linker** | `kldload`, `kldstat`, `kldfind`, `modfind`, `modstat`, and what loads modules by name | [15](15-modules.md) |
| **Boot** | `loader.conf`, the kernel environment (`kenv`), tunables, root-mount behaviour | [02](02-arch-boot.md) |
| **Errors and limits** | Which errno, in which order of checking; limits; atomicity; what is restarted after a signal | The code, and tests |
| **Timing** | What programs may assume about how long things take (charter D12) | Measurement |

### What is not contract

- Any in-kernel interface, and the binary format of kernel modules.
- Kernel memory through `/dev/kmem` or `kvm(3)`, and the crash-dump format (charter D8).
- The text of console messages, except those a base-system script matches.
- Anything behind an option that `GENERIC` lacks, or on our published omission list.
- A `sysctl` node that describes an internal structure we do not have. It is absent, not faked.

## Measure first

Before building a surface, measure what uses it. The base system is finite, and we have its source.

1. **Trace stock.** *Done from boot to installing a package: `./kb measure`.* Boot the reference kernel to multi-user, run the milestone's exit test, and record every system call, every `sysctl` name, every `ioctl` number and every device node opened.
2. **Scan the source.** *Not done yet.* Userland's source names the `sysctl`s and `ioctl`s it uses. A scan of `freebsd-src` outside `sys/` gives the upper bound for the base system.
3. **Keep the lists in the repository**, one set per ISA, in [`docs/contract/`](../contract/README.md). A milestone's steps are corrected from them.

The lists turn "the `sysctl` tree" from an unbounded promise into a counted one. Ports and third-party programs widen it later, measured the same way.

## Structure of L6

```text
 user trap ─► entry (L1) ─► decode ─► authorise ─► service call (L5) ─► encode ─► return
                              │           │                                │
                       typed arguments  Capsicum mode,              FreeBSD's errno,
                       or an errno      rights, audit               layouts, truncation rules
```

### Decode

A generator reads `syscalls.master` and writes, for each call: the number, the argument types, the capability-mode marking and the audit event. For each call we write one decode function, which turns raw registers into a typed request or an errno:

- an integer flag word becomes a `BitFlags` value, with unknown bits refused where stock refuses them;
- a user pointer and a length become a checked user range ([06](06-memory.md));
- a descriptor number becomes a reference typed by the rights the call needs ([10](10-process-security.md));
- a structure from userland is copied in once and parsed. Nothing reads user memory twice.

A service never sees a raw argument, and L6 never contains logic that belongs to a service.

### The ABI module

`contract/abi` holds FreeBSD's own headers, imported unchanged from the reference revision and recorded in `IMPORTS.tsv`. Swift sees their structures through the C importer, so a layout is never retyped by hand ([01](01-types.md)).

- C `static_assert`s pin the size and the offsets of every structure that crosses the boundary, so a change in the reference revision fails the build and is not silently absorbed.
- Constants that are macros with casts, such as `ioctl` numbers, do not import. `./kb abi` writes them out as typed Swift constants, in one namespace for each header: devices reuse each other's numbers.
- Unions and bit-fields import. Trailing arrays do not, and get accessors written once, in this module.
- A structure is copied out only as a `Record`, whose memory was zeroed first. The low-level design is [`abi-import`](../lld/abi-import.md).

This is the one place where a C header owns a layout for a better reason than a language limit: the contract is defined in C, by FreeBSD.

### Encode

Results go back through the same checked user ranges, with FreeBSD's rules for short buffers. Those rules differ by call: some truncate, some fail with `ENOMEM`, some report the needed size. Each is recorded from stock.

## `sysctl` as a projection

The tree is rendered from real state. It is not stored.

```swift
// [kernel] sketch
enum NodeKind {
    case integer(read: IntegerReader, write: IntegerWriter?)      // method-table entries
    case string(read: StringReader, write: StringWriter?)
    case structure(format: StructureFormat, render: Renderer)     // kinfo_proc and friends
    case subtree(SubtreeId)
    case dynamic(enumerate: Enumerator)                           // dev.*, per-interface, per-jail
}
```

- **Names and numbers.** Programs look nodes up by name, and some by number. Both, and the tree's self-description calls, match stock.
- **Structures.** A renderer fills FreeBSD's structure from our state. Fields with no counterpart are zero, and each such field is listed.
- **Visibility.** A renderer gets its rows from an iterator that already applies jail and credential visibility ([10](10-process-security.md)).
- **Writable nodes** are typed setters with ranges. A tunable and its run-time `sysctl` are one declaration ([02](02-arch-boot.md)).
- **Driver nodes.** `dev.<driver>.<unit>.*` is rendered from the machine graph and from the typed properties each driver declares ([03](03-machine-graph.md), [08](08-drivers.md)).
- **Our own state** lives under one new top-level branch, which cannot collide with a FreeBSD name.

Rule 5 of the [architecture](../architecture.md) is enforced here: a service exposes typed state, and only L6 knows that `ps` wants it as a `kinfo_proc`.

## `devfs` and `ioctl`

`/dev` is a projection of the nodes that leases have published ([07](07-lifetimes.md)), under FreeBSD's names, with `devfs.rules` and rulesets as in stock, and with `devd` events on arrival and departure.

An `ioctl` number encodes direction and size. L6 copies in and out by that encoding, then hands the bytes to the owner's decoder, which produces a typed request. Common families (terminals, disks, network interfaces, `pci`, `cam`, `geom`) are decoded once by their service. A driver's private ioctls are a typed table the driver declares.

## The shared page

FreeBSD maps one page into every process, holding the signal trampoline and the data for fast time calls. libc reads it through the auxiliary vector. Its layout is taken from the reference revision's headers, and the time data is updated by [05](05-execution.md)'s clock.

## Tracing and debugging interfaces

`ktrace`, `ptrace`, and the hooks DTrace will need (charter D9) all sit at the decode and encode steps. Because every call passes through one typed path, they are designed there once.

## Compatibility levels

`syscalls.master` marks old calls by the release they served. Charter D4 keeps those back to FreeBSD 14. The generator takes the cut-off as a parameter, so changing the decision is a one-line change and a list of new functions to write.

## Stubs

**There are no silent stubs.** A call, a node or an ioctl is in one of three states:

| State | Behaviour |
|---|---|
| Implemented | As stock, and tested against it |
| Absent by decision | The error that a stock kernel built without the feature gives, and a line on the omission list |
| Not yet built | The same error, plus one log line naming the caller, and a row in the measured list marked missing |

Returning success without doing the work is never allowed.

## Open questions

- How many `sysctl` nodes does the whole base system read? From boot to installing a package it is about 150 on amd64 ([measured](../contract/README.md)). The scan of the source will give the upper bound.
- Structures that expose kernel pointers as opaque identifiers (`kinfo_file`, `xsocket`): programs compare them for equality. Stable fake identifiers are needed.
- Programs outside base that read kernel memory through `kvm(3)`. Which popular ports still do?
- The reference revision is a development branch. How often do its structures change before 16.0, and what does each move cost?
- The Linux-compatibility layer of FreeBSD is itself a contract of a second kind. It is a non-goal now. Does anything in L6 need to keep the way open?
