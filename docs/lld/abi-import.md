# LLD: `abi-import`

*Draft of 2026-12-24, for the owner's review. No code is written yet.* M0 step 5. High-level design: [13 The FreeBSD contract](../design/13-contract.md), and [01](../design/01-types.md#the-c-boundary) for the C boundary.

**Purpose.** Give Swift every structure, constant and system call of FreeBSD's contract from FreeBSD's own files, so that none is retyped by hand, and make a silent difference from stock impossible.

## What the experiment showed

Run on 2026-12-24 with Swift 6.4.4, our flags and all three ISAs, on the reference revision. Two sets of headers: every kernel header that FreeBSD installs (about 1,100 per ISA), and a curated list of about 170 that covers what [the measurement](../contract/README.md) found.

| Question | Answer |
|---|---|
| Which headers does the importer accept? | In the view a program has (no `_KERNEL`), about 75% of all installed ones, alone or after a short prelude. The rest are mostly internal to the kernel. More than 800 fit in one module together |
| Are layouts right? | **Only with `__FreeBSD__` defined.** Without it, `bsm/audit.h` silently chooses another layout, and 21 sizes and offsets are wrong. With it, all of the 6,100 to 6,600 sizes, alignments and offsets of the curated set equal those of FreeBSD's own target. Swift's sizes equal C's for every structure it imports |
| Can other headers get in? | **Yes.** On a bare-metal target, clang still searches the build machine's `/usr/include`, and took Linux's `time.h`. `-nostdlibinc` stops it |
| Unions, bit-fields, unnamed members | All import, and at `-Osize` compile to plain loads, stores and masks |
| Trailing arrays (`x[]`) | The structure imports and the field does not. 7 in the curated set |
| Other fields that do not import | Arrays of unnamed structures, and arrays of 128-bit integers. In the curated set that is debug and floating-point registers |
| Types that do not import | Those aligned to a cache line or a page. All are internal to the kernel |
| Constants | About 94% of the integer macros import. Those with a cast, a `sizeof` or a macro call do not. That includes **every one** of the 537 `ioctl` numbers, and all Capsicum rights |
| `ioctl` numbers as one enum | Not possible. 13 numbers in the curated set have two names. In ten cases two devices use one number for different things: `0x80047460` is `TIOCEXT` on a terminal and `TUNSIFHEAD` on a tunnel. All values are equal on the three ISAs |
| Structures that hold a pointer | Swift makes every use of them `unsafe`, even of an integer field. `kinfo_proc` and `kevent` are among them |
| **Padding** | **Swift does not clear it.** `var p = T()` writes the fields only. At `-Osize`, the padding of a structure on the stack held what was there before. `-Onone` hides this |
| Cost | 0.13 s to compile one file against the curated set |

## Files

```text
contract/abi/
├── freebsd/            FreeBSD's files, byte-identical, under their own paths
│   ├── sys/…           with sys/amd64/include, sys/arm64/include, sys/riscv/include, sys/x86/include
│   └── include/…       the four that sys/ includes: time.h, termios.h, stdbool.h, xlocale/_time.h
├── headers.txt         the curated list: what the contract needs, in include order
├── include/
│   ├── abi.h           generated from headers.txt
│   ├── accessors.h     ours: `static inline` access to what does not import
│   └── module.modulemap
├── generated/          Swift and C written by `./kb abi`, checked in
└── *.swift             ours: Record, Ioctl, typed views
```

- `headers.txt` is written by hand. The rest of `freebsd/` is its closure: 385 files and 3 MB for the three ISAs. A header is added when a milestone needs it, not before.
- `IMPORTS.tsv` gets a row for each file, with its licence. The licences found are BSD (2, 3 and 4 clauses), MIT, MIT-CMU and Beerware. None is GPL or CDDL. Files with no licence text of their own are recorded as covered by FreeBSD's `COPYRIGHT`, and the twelve that mention four clauses are marked.
- `<machine/…>` and `<x86/…>` have no fixed path in FreeBSD's tree. The build makes a directory with links to the right ones in `build/<isa>/abi/`.

## Two clang modules

| Module | Contains | Imported by |
|---|---|---|
| `CLoader` | The loader's metadata: `sys/linker.h`, `machine/metadata.h` and what they need | `arch` (L1) |
| `CFreeBSD` | The whole curated list | The Swift module `ABI`, and through it L6 only |

A structure that is in both is one type to Swift. This was tested. On-disk formats, such as UFS's, are not part of this module. The filesystem's own module will import them the same way.

Flags for both, in `cmake/toolchain.cmake`: `-nostdlibinc` for all C and Swift, and `-D__FreeBSD__=16` for code that imports these modules. `_KERNEL` is never defined: what it adds is not contract, and it needs files that a kernel configuration generates.

## What is generated

`./kb abi` runs the pinned clang on the curated headers and writes the results. **They are checked in**, so that moving the reference revision shows every change of the contract as a diff. `./kb test` generates them again for each ISA and fails if anything differs.

| File | From | Contents |
|---|---|---|
| `Ioctls.swift` | `ioctl` macros, evaluated by clang | Constants of type `Ioctl`, in one namespace for each header, since numbers repeat |
| `Constants.swift` | Macros that do not import, by the families listed in `headers.txt` | Capsicum rights first. A family is added when it is needed |
| `Syscalls.swift` | `syscalls.master` | For each call: number, name, argument types with their direction, capability-mode marking, audit event, and the release for compatibility calls |
| `layout.<isa>.c` | Sizes, alignments and offsets, computed with **FreeBSD's target** | `static_assert`s, compiled with **ours**. This is the check that would have caught the audit structures |

```swift
// [kernel] sketch
struct Ioctl: Equatable { let rawValue: UInt }        // direction and size are computed from it
enum TTYCOM { static var TIOCGWINSZ: Ioctl { Ioctl(rawValue: 0x40087468) } }
```

Swift constants, and not the C23 enums that the HLD proposes: a C enum could not use FreeBSD's names, because those are macros. A `switch` over such constants was compiled and run at both optimisation levels.

The generator is part of `kb` and written in Swift. It parses `syscalls.master` itself, and a test compares its numbers and names with FreeBSD's own `sys/syscall.h`. How a call uses this table belongs to the `syscall-path` LLD.

## Records: how a structure leaves the kernel

Padding must never reach userland, so **no function that copies out accepts a structure**. The only way out is a buffer that was zeroed first, with the structure built in place:

```swift
// [kernel] sketch
struct Record<T: BitwiseCopyable>: ~Copyable {
    init(in buffer: consuming ZeroedBuffer)           // refuses one that is too small or misaligned
    mutating func fill(_ body: (inout T) -> Void)     // sets fields in place
    var bytes: RawSpan { get }                        // what copy-out takes
}
```

- Inside `fill`, only fields are assigned. The language does not promise that assigning a whole structure leaves its padding alone.
- The experiment ran this shape on amd64 at `-Onone`, `-O` and `-Osize` over memory filled with `0xAA`. No old byte survived.
- It becomes a test that runs on all three ISAs with every structure we copy out, and it checks each byte.
- On the way in, a structure is copied once from userland into a local, and then parsed. The curated set has no `bool` field, whose invalid values would be undefined behaviour in Swift. The generator refuses one if it appears.

## Keeping `unsafe` out of L6

L6 has an `unsafe` ceiling of zero, but uses `kinfo_proc` and others that hold pointers. Before FreeBSD's header, `abi.h` declares:

```c
struct __attribute__((swift_attr("safe"))) kinfo_proc;
```

The attribute carries over to the real definition, and the header stays unchanged. Its plain fields then need no `unsafe`, and its pointer and union fields still do. Those get typed accessors in `ABI`, written once, where `unsafe` is allowed and counted. Clang's API notes would be the usual tool. They had no effect in the experiment. The cause is not known.

Trailing arrays and the register arrays get `static inline` functions in `accessors.h` that return a pointer. `ABI` turns that into a `Span` with the length the structure states, checked against the buffer.

## When something fails

| Failure | What happens |
|---|---|
| The reference moves and a layout changes | The generated files differ, and the diff shows which |
| A flag or macro changes a layout only for us | `layout.<isa>.c` does not compile |
| A header of the build machine is picked up | It is not found, and the build stops |
| A new macro cannot be evaluated | The generator names it and stops. It never leaves one out silently |

## Steps

1. The two flags, and compiler probes for: host headers refused, padding not cleared, the `safe` declaration, `ioctl` macros not imported.
2. `./kb abi` copies the closure and writes `IMPORTS.tsv`.
3. The two clang modules, the layout checks, and `CLoader` in `arch`.
4. `Ioctls`, `Constants` and `Syscalls`, with the comparison against `sys/syscall.h`.
5. `Record` and the accessors, with the padding test.

**Done when** all three ISAs build with the layout checks, every `ioctl` number in `docs/contract/` has a name or is listed as left out, and a changed offset, a host header and a stale generated file each fail the build or the tests. Three measured numbers have no name today: they belong to wireless, `pfsync` and IPsec interfaces, which `ifconfig` asks every interface about.

## Left out

- `errno` belongs to the `foundation` LLD, because the lowest layer uses it. Its values will be checked against FreeBSD's header here.
- Decoding and dispatch (`syscall-path`, M2), and rendering `sysctl` structures (`sysctl-projection`, M4).
- Old layouts for binaries from before FreeBSD 14, as charter D4 proposes.

## For the owner to decide

1. **Generated files are checked in**, which adds some thousands of lines to the repository, instead of being made at each build. Recommended, for the diff when the reference moves.
2. **The curated list grows by milestone**, instead of importing everything at once. Recommended: everything would be more than 1,000 files, most of them for hardware we do not have.

## Changes to the high-level designs, once this is accepted

- [01](../design/01-types.md): constants with casts become generated Swift, not C23 enums. The two compiler flags, and the padding rule.
- [13](../design/13-contract.md): the same for `ioctl` numbers, and that they need a namespace.
