# 11 Files and storage

**Purpose.** Provide the filesystem interface, the filesystems themselves, the cache between them and the disks, and the storage graph that turns raw disks into what filesystems mount.

## What it replaces

Three FreeBSD subsystems, each with a strong design of its own:

| Subsystem | What it is | What we keep | What changes |
|---|---|---|---|
| **VFS** | Vnodes, the operations vector, the name cache, mounts, vnode locking | The model and every visible behaviour | Vnode state and locking become typed. A filesystem's operations are a checked table |
| **Buffer cache and VM** | `struct buf`, joined to the VM object of each vnode | One cache of file pages | It is the page cache of [06](06-memory.md) directly. Block-device buffering is a client of it, not a second cache |
| **GEOM** | A graph of classes, geoms, providers and consumers that transform block devices | The model, the names, the control interface, the orphan-and-wither ending | Its endings come from [07](07-lifetimes.md). Its event thread's ordering becomes explicit |
| **CAM** | The SCSI and ATA transport layer | The command-set knowledge and the pass-through interface | Attach order and lifetimes come from [03](03-machine-graph.md) and [07](07-lifetimes.md) |

## Files

### Vnodes

```swift
// [kernel] sketch
enum VnodeState {
    case constructing
    case active(users: UInt32)
    case cached                 // no users; may be reclaimed
    case reclaiming             // its filesystem is letting go of it
    case dead                   // forcibly unmounted or revoked; every operation fails
}
```

FreeBSD's vnode life cycle (hold counts, use counts, the free list, `VIRF_DOOMED`, reclamation under a forced unmount) is where much of VFS's difficulty lies. Here it is one state machine, changed under one lock, in a **lib** module that the model checker runs ([14](14-verification.md)). The low-level design is [`vnode-layer`](../lld/vnode-layer.md).

- **Operations** are a method table that each filesystem registers. Registration checks that every required entry is present and that optional ones have defaults.
- **Locking** is ours: locks do not nest, and the layer takes all locks of a `rename`. A ported filesystem changes at those places. A locked vnode is a value that cannot be kept: an operation that needs the exclusive lock takes it `inout`, so calling it unlocked does not compile.
- **Lookup** uses a name cache with lock-free reads, as FreeBSD's does, on the reclamation mechanism of [05](05-execution.md). Path resolution honours Capsicum's rules (no `..` out of a directory descriptor), jail roots and `O_RESOLVE_BENEATH`.
- **A dead vnode** is the ending of [07](07-lifetimes.md) seen from above: descriptors remain, operations fail.

### The page cache

File data lives in the VM object of its vnode ([06](06-memory.md)). Reading, writing, mapping and `sendfile` all use those pages. Write-back, read-ahead and `fsync` are the cache's, with the filesystem supplying only the mapping from file offset to disk block.

A write error is reported to each open file once, at its next `fsync` or `close`, and is not lost if nobody is waiting when it happens.

### Descriptors

The descriptor table, `kqueue` filters for vnodes, advisory and POSIX locks, `flock`, extended attributes, ACLs (POSIX.1e and NFSv4), `aio`, `sendfile`, `copy_file_range`, and `O_*` and `AT_*` flag behaviour are contract. Each descriptor is typed by its Capsicum rights at lookup ([10](10-process-security.md)).

## Filesystems

| Filesystem | Why | Source | When |
|---|---|---|---|
| `devfs` | `/dev` | Ours; a projection of leases' published nodes ([13](13-contract.md)) | M2 |
| `tmpfs` | `/tmp`, memory disks | Ours, by stock's behaviour | M2 |
| `msdosfs` | The EFI system partition | Port | M3 |
| **UFS2** with soft updates and journalling | The first root filesystem (charter D6) | Port from `sys/ufs` | M3 |
| `nullfs`, `fdescfs`, `procfs`, `tmpfs` in jails | Jails and base tools | Port | With jails |
| `cd9660`, `udf` | Install media | Port | Later |
| NFS client and server | `GENERIC` has both | Port; large | Later |
| `fusefs` | User filesystems | Port | Later |
| **ZFS** | What most installations use | To be decided ([below](#zfs)) | Z track |
| `ext2fs`, `p9fs`, `smbfs`, `unionfs`, `autofs`, `tarfs` | Modules on stock | Decide one by one | Later |

Each filesystem is two modules:

- **The format**, as **lib** code: on-disk structures parsed from byte spans, allocation and directory algorithms, journal replay. It runs on the host, where it is fuzzed and where it reads and checks images made by stock FreeBSD.
- **Its place in the kernel:** the operations table, and the glue to the page cache and the vnode layer.

UFS is the measure of the design. It has soft updates, a journal, snapshots, quotas, ACLs and extended attributes, and its consistency rules are subtle. Its port keeps the algorithms and their authors' names. The test is that disks written by either kernel pass `fsck_ffs` and mount on the other, including after power is cut at random points.

## ZFS

**How ZFS is supported is not decided** (charter D6). Most FreeBSD installations use it, so it cannot be left out for good.

### The preferred direction: a native, compatible ZFS

OpenZFS is a fine filesystem inside a large amount of something else. It is written against Solaris's kernel interface, and every other system runs it on a portability layer that imitates that kernel: its locks, its memory allocator, its task queues, its vnode and credential types, its own cache beside the system's. Building it here would mean imitating FreeBSD's imitation of Solaris.

What userland and disks actually require is much narrower:

| Must be compatible | Why |
|---|---|
| The on-disk format, with the feature flags that the reference release enables on a new pool | Existing pools import, and pools we write import on stock |
| Send streams | `zfs send` and `receive` between our systems and others |
| The `/dev/zfs` ioctls and their `nvlist` contents | The reference userland's `zfs`, `zpool` and `libzfs` run unmodified |
| Properties, names, snapshots, clones, boot environments, as the tools show them | Scripts and `bectl` depend on them |
| What the loader reads | Root on ZFS boots through the unmodified `loader.efi` |

Everything else is ours to design, and fits this kernel better than a port could:

- **One cache.** File data lives in the page cache ([06](06-memory.md)), not in a second cache that fights the page daemon for memory.
- **The storage graph for devices.** Pool members are providers. Their endings are the lease's ([07](07-lifetimes.md)).
- **The format as lib code.** Block pointers, the object layer, the intent log and the space maps are parsed from byte spans by code that runs on the host, is fuzzed, and is checked against pools made by stock.
- **Typed transactions.** A transaction group's states are an enum, and a block is owned until it is written.
- **No `unsafe`, and no C.**

It is a very large piece of work, on a format where a mistake loses data. The order is therefore read-only first, and writing only when round trips with stock survive power cuts ([14](14-verification.md)).

### Sources and licence

A BSD-licensed ZFS cannot be translated from CDDL code. Until D6 is settled, OpenZFS's sources are not read (charter, "Licence and provenance"). Z0 lists what can be:

- the published on-disk format specification, and the public design papers and talks;
- FreeBSD's boot-loader reader in `stand/libsa/zfs`, a read-only implementation whose main files are BSD-licensed. It includes CDDL files from `sys/cddl/boot/zfs`, so each file's header is checked first;
- pools themselves, examined with stock's `zdb`;
- for what none of these cover, a clean-room spec, by the process already used for hardware.

Whether those sources are enough to write a *writing* implementation is the main thing Z0 has to find out.

### The alternative: OpenZFS as a C module

Built from source, under its own licence, on the foreign-module interface of [15](15-modules.md). It works sooner and is proven. It costs that interface, a second cache, and C with full access to the kernel.

## The storage graph

GEOM's model is right, and its visible form is contract: `geom` and `gpart` talk to `/dev/geom.ctl`, tools read `kern.geom.confxml`, and device names such as `nda0p2`, `gpt/label` and `mirror/gm0` come from it.

- **Classes** are method tables: taste a provider, create a geom, start a request, handle an orphan.
- **Tasting** offers each new provider to each class, which is how partitions and labels appear without configuration.
- **Requests** (`bio`) go down and completions come up. A request is an owned value: it is completed exactly once, because completing consumes it.
- **Topology changes** are serialised by one owner, and the order in which userland sees them matches stock.
- **Endings** are the lease's, presented as GEOM's orphan, wither and spoil ([07](07-lifetimes.md)).

Classes needed first: disk, partition (GPT, and MBR for media), label, and `md` memory disks. Then mirror, stripe, concat, `eli` encryption, and the others that `GENERIC` includes or ships as modules, by measured use.

## Disks

- **NVMe** is direct: the driver offers a disk ([08](08-drivers.md)). `nvmecontrol` and its pass-through ioctls are contract.
- **SCSI, ATA, USB storage, SD and eMMC** go through a transport library holding CAM's command-set knowledge: discovery, error recovery, command translation.
- **`camcontrol` and `pass(4)`** reach deep into CAM's structures. How much of that is needed is an open question below.
- **Request scheduling**, `TRIM` and flush ordering are in one place, above the drivers.

## What userland sees

Besides the calls: `mount` and `nmount` with their option names, `statfs` and `getfsstat`, `fstab` and root-mount behaviour including `vfs.root.mountfrom` and the mount-root prompt, `mdconfig`, `swapon` on a device, dumps to a device, `gpart`, `geom`, `diskinfo`, `camcontrol`, `nvmecontrol`, quotas, and `vfs.*` tunables. Each is measured in use before it is built ([13](13-contract.md)).

## Open questions

- CAM as contract: can `camcontrol`'s common commands be served by a narrow pass-through, or do its tools need CAM's own structures rendered?
- NFS is tens of thousands of lines and in `GENERIC`. Is it in the first reference configuration, or on the omission list at first?
- Soft updates are famously intricate. Port them faithfully first, and only then consider restructuring.
- Which ZFS feature flags are required for a pool made by the reference release, and which may be refused at import as read-only-compatible or unsupported?
- ZFS native encryption and raw sends use the crypto framework too.
- Disk encryption needs the crypto framework ([12](12-network.md) shares it for IPsec and TLS). Where does that framework live?
