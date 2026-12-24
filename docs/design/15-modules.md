# 15 Kernel modules and foreign C code

**Purpose.** Say what a loadable module is here, how FreeBSD's module interface looks to userland, and on what terms C code from other projects may run in the kernel.

## What FreeBSD does

FreeBSD's kernel linker loads `.ko` files, which are ELF objects, from `/boot/kernel` and `/boot/modules`. A module declares its name, version and dependencies, and registers itself through linker sets and `SYSINIT`s. The in-kernel interface it is built against is kept stable within a stable branch.

Modules are not an extra. A default system depends on them:

- the loader preloads those named in `loader.conf` (`zfs_load="YES"`, on every root-on-ZFS system), before the kernel starts;
- `ifconfig`, `mount`, `kldload` in service scripts, and `devd` through `devmatch` load them by name on demand;
- `kldstat` lists them, and scripts test for them.

## Two halves

**The userland half is contract** ([13](13-contract.md)): `kldload(2)`, `kldunload`, `kldfind`, `kldnext`, `kldstat`, `kldsym`, `modfind`, `modstat`, the names of modules, the `loader.conf` settings, and the loader's metadata for preloaded files ([02](02-arch-boot.md)).

**The kernel half is not.** We keep no FreeBSD in-kernel interface, so no stock `.ko` can load. `/boot/kernel` is installed with the kernel and holds only our own modules, under FreeBSD's names where they provide the same thing.

So `kldload if_bridge` succeeds: the name resolves to our module of that name, or to a feature already in the kernel image, as it does on stock when a driver is compiled in. `kldstat` lists both. A name we do not provide fails with the error stock gives for a missing file.

## Native modules

A native module is Swift, built with the kernel against the same layer interfaces, and linked at load time.

| Aspect | Design |
|---|---|
| Format | An ELF object, as the loader and `kldload` expect |
| Entry | One declaration: name, version, dependencies, and a table of what it registers (a driver, a filesystem, a protocol, a MAC policy, a GEOM class) |
| Registration | Through the method tables of [01](01-types.md). The table is checked at load. A module with a missing required entry is refused |
| Version check | A module is built for one kernel build. An identifier of the interface it was compiled against is checked at load. There is no promise across builds, and so no hidden promise to break |
| Unloading | An ending ([07](07-lifetimes.md)): every registration is a grant in the module's ledger. Unload closes the gates, drains, and requires an empty ledger. A module that cannot empty it stays, and says why |
| Safety | The same `unsafe` ceilings as code in the image. A driver module's ceiling is zero |

Embedded Swift has consequences here, to be settled by experiment in the module track's first step:

- Generic code is specialised into the module that uses it, so a module carries its own copies. That is acceptable, and it is why the interface between the image and a module is **non-generic**: method tables and concrete types only.
- A global is emitted in each module that refers to it. One static image merges the copies, but separately loaded objects would not. So kernel state that a module reaches is reached through functions the image exports, never through a global named in the module.
- The exported interface is therefore a deliberate, small, C-callable surface, generated from one description, with Swift wrappers on the module's side that restore the types.

### What is a module and what is in the image

Following `GENERIC`: what it compiles in, we link into the image, and what FreeBSD ships as a module is a module, unless the first milestones need it earlier. Until the module track reaches its first exit, everything is in the image and the linker calls report it so.

## Foreign C modules

Some code may prove too large to rewrite soon and too valuable to lack. Such code could run as a C module, built **from source**, against an interface we provide. That interface is **`ckpi`**: a C-callable layer in L4, shaped like the part of FreeBSD's kernel interface that the foreign code uses.

**The list of foreign modules is empty, and `ckpi` is not built until it has an entry.** This section is the terms on which an entry would be accepted. Accepting one is a charter decision.

Rules:

1. **A short published list.** Each entry names what it is, why it is not rewritten, and what would replace it.
2. **From source, never a stock binary.** The module is compiled by our build against `ckpi`'s headers.
3. **One-way.** The foreign module calls `ckpi`. Nothing of ours calls the foreign module except through the tables it registers (a filesystem, a GEOM class, a character device). No other module of ours depends on `ckpi` ([architecture](../architecture.md), rule 3).
4. **Its licence stays its own.** It is built as a separate module, from an unmodified upstream tree with its patches listed, and none of its text enters a BSD-licensed file. `ckpi` itself is ours, BSD-2-Clause. Where its headers must match FreeBSD's declarations, they are derived from FreeBSD's BSD-licensed headers and say so.
5. **Loading one is visible.** `kldstat` marks it, and a `sysctl` under our own branch lists foreign modules. A kernel with one loaded has C code with full access to its address space, and says so.
6. **Removable.** The day a native replacement exists, the entry and the part of `ckpi` only it used are deleted.

### The shape of `ckpi`

It is not a second kernel interface. Each `ckpi` function is a thin adapter onto the real one:

| The foreign code expects | `ckpi` provides | Onto |
|---|---|---|
| Sleepable and spin mutexes, shared-exclusive locks, condition variables | C functions over opaque storage | The locks of [05](05-execution.md). The context tokens are created at the boundary, where the C side asserts its context |
| `malloc`, zone allocation, `kmem` | The same names | [06](06-memory.md). Failure is returned as `NULL`, as the C code expects where it passes the no-wait flag |
| Task queues, kernel threads, callouts | The same shapes | [05](05-execution.md), through a lease owned by the module |
| The vnode operations vector and VFS calls | FreeBSD's vnode interface, as far as the module uses it | [11](11-storage.md). This is the widest part |
| GEOM consumers and providers, `bio` | The same shapes | [11](11-storage.md) |
| `sysctl` declarations, `SYSINIT`, module events | Macros that register through our tables | [13](13-contract.md) and this document |
| `copyin`, `copyout`, `uio` | The same names | The one checked user-copy routine ([02](02-arch-boot.md)) |

The unsafe code this needs is confined to `ckpi`, counted in `unsafe.tsv`, and is the only place in L4 where the ceiling is not zero.

### Candidates, none accepted

- **OpenZFS.** The preferred direction for ZFS is a native, compatible implementation ([11](11-storage.md#zfs), charter D6). OpenZFS as a foreign module is the alternative if that proves out of reach. Its FreeBSD port sits on FreeBSD's kernel interface directly, on top of its own layer that imitates Solaris's, so `ckpi` would have to look enough like FreeBSD for that port to build. The widest parts would be the vnode interface and the memory allocator. Before accepting it, list every kernel function, macro, structure field and header the port uses, from a build. That count is the cost.
- **ACPICA.** Charter D7 proposes our own interpreter. If that fails, ACPICA is the fallback. It asks for a far smaller interface than a filesystem does.
- **DTrace.** CDDL, with deep hooks. Charter D9 defers it.
- **Linux's graphics drivers on a compatibility layer,** as stock FreeBSD runs them. Refused: [09](09-accelerators.md) writes a native DRM core and native drivers (charter D14).
- **NVIDIA's own kernel modules.** Not planned. The bet is on Nova as the reference for a native driver (charter D15).
- **FreeBSD's own C drivers, unported.** Tempting as a shortcut, and refused: it would make `ckpi` grow into the whole of FreeBSD's driver interface, which is exactly the stable in-kernel interface the charter declines to keep.

## Open questions

- Can a Swift module be linked against the image at load time on 6.4 at all, given how Embedded Swift emits generics and globals? The first experiment of the track. If not, native "modules" are linked into the image and only C modules load, until the toolchain allows more.
- Symbol resolution: the image exports a generated list. How is its interface identifier computed?
- `kldsym` and `kldstat -v` expose symbols and addresses. What reads them besides debuggers?
- Signing of modules, and whether loading a foreign module can be forbidden by a secure-level setting.
- If no foreign module is ever accepted, this half of the document and rule 3's exception in the architecture are deleted.
