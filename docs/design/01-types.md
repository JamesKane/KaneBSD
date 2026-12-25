# 01 Type discipline in Embedded Swift

**Purpose.** Say how the kernel is written: which Swift it may use, how state becomes types, where `unsafe`, C and assembly may appear, and which build checks stand in for what the language does not enforce.

The evidence for this document is `../rust-to-swift-idioms` (the guide, and the compile probes in `repro/`) and `../VectraOS`, a working Embedded Swift kernel on the same three ISAs. Where this document states what the compiler does, a probe there shows it. The Swift in these designs is a sketch. None of it has been compiled, except where a probe is named.

## Toolchain

| | Choice |
|---|---|
| Compiler | Swift 6.4.4 (D13), pinned by `.swift-version`, with the clang, lld and llvm tools it ships |
| Kernel flags | `-enable-experimental-feature Embedded`, `-enable-experimental-feature Lifetimes`, `RawLayout` for the foundation module only, `-strict-memory-safety`, `-Werror StrictMemorySafety`, `-Werror EmbeddedRestrictions`, whole-module, `-Osize`. All of them are in `cmake/toolchain.cmake` |
| Targets | `x86_64-unknown-none-elf`, `aarch64-none-none-elf`, `riscv64-none-none-eabi`: the names Swift ships its embedded library under |
| Build | CMake and Ninja for kernel images, one tree per ISA under `build/<isa>/`. SwiftPM for host tools and host tests |
| Front door | One command builds, boots, tests and compares with the oracle. `./kb`, written in Swift and built by SwiftPM. No Python |

Embedded Swift is itself an experimental feature, so "no experimental features" is not an available rule. The rule is: the accepted ones are listed here, and adding one is a charter decision.

**`-ffreestanding` is not passed to Swift's C importer.** With it, LLVM inlines no C function into Swift, because the two then differ in which library functions the compiler may assume. Every device-register access would become a call. C files of our own are still compiled with it.

**`-nostdlibinc` is passed to both.** Without it, clang looks in the build machine's `/usr/include`, on a bare-metal target too.

### Why 6.4.4

Compared with 6.4.0 on 2026-12-24:

- The idiom guide's 34 single-module probes give the same results and the same machine code on all three ISAs, at `-Onone` and `-Osize`. Its cross-module probe was not run.
- VectraOS builds with both. Its boot tests in QEMU give the same results: all 46 on AMD64, where the same two fail with either compiler, and a core set on ARM64 (15) and RV64 (13), where all pass.
- 6.4.4 has later fixes to the optimiser, among them a use-after-free and the order of destruction.
- It lifts no limit this design works around. Reference counting still skips objects at kernel addresses. The typed-throws fault below is still there.

Not compared: speed, and anything on real hardware.

## Tiers

Different code runs under different rules. Every Swift snippet in these designs belongs to one tier.

| Tier | Where | What it may use |
|---|---|---|
| **kernel** | everything linked into the kernel image and its modules | Ownership only. No classes, no `Array`, `String`, `Dictionary` or `Set`, no existentials, no escaping closures that capture, no untyped `throws`, no `OptionSet`, no key paths, no floating point |
| **lib** | code shared by the kernel and host tests: parsers, formats, algorithms | The kernel's rules, because the strictest user decides |
| **host** | tools and tests on the build machine | Full Swift |

There is no loader tier. FreeBSD's `loader.efi` starts the kernel (charter D2), so we write no code that runs without a heap.

### Why the kernel has no reference counting

On 6.4, Embedded Swift treats any object pointer with bit 63 set as immortal, and every kernel address has that bit. Retain and release would do nothing: objects would leak and uniqueness checks would fail. So the kernel uses no feature that is built on reference counting, and a link check proves it (charter D5). A change on Swift's `main` removes this limit. It is retested on 6.5, and until then nothing in these designs depends on it.

This costs less here than it would elsewhere. FreeBSD's kernel objects already carry their own counts (`refcount(9)`), their own method tables (`kobj`, `vop_vector`, `cdevsw`, `protosw`) and their own locks. The no-ARC rule asks for the same shapes, with ownership checked by the compiler.

## State is a type

| Need | Form | Note |
|---|---|---|
| A value in one of several states | `enum` with associated values | In the kernel, payloads are trivial: integers, addresses, other such enums |
| A resource with one owner and an ending | `struct …: ~Copyable` with `deinit` | `consuming func` for a step that ends it. `discard self` to end it without the `deinit` |
| A step from one state to the next | a `consuming func` from one `~Copyable` type to another: `Controller.Reset` → `Controller.Ready` | Preferred to a generic `Controller<State>`: every instance of a generic is specialised into each module that uses it |
| A value that must not outlive another | `~Escapable`, with a lifetime dependence | The powered handle of [04](04-power.md) is one |
| An address or a unit | one generic `Address<Space>` with the arithmetic in one extension | `Address<Physical> + 4096` compiles to one add and a test for overflow. Physical, kernel-virtual, user-virtual and bus addresses do not mix |
| Flags | a `BitFlags` protocol with `\|` | Never `OptionSet`: its array literal can allocate, depending on code nearby |
| Proof of context | a zero-sized `~Copyable` token passed `inout`. Passed `borrowing`, a closure that must not have it could capture it | `Sleepable`, `InInterrupt`, `InEpoch` ([05](05-execution.md)). It compiles to nothing |
| An unknown value from outside | a case that keeps it, `other(UInt16)`, or a thrown error | Decide at each parser. `init(rawValue:)` silently chooses rejection |

```swift
// [kernel] sketch
enum IslandState {
    case off
    case rising(step: UInt8)
    case on(holders: UInt32)
    case falling(step: UInt8)
    case failed(step: UInt8, errno: Errno)
    case pinned(holder: LeaseId)     // a lease is ending, and something still holds power
}
```

### When not to use a type

- The states are a plain number: a count, a size, a priority. Use an integer and a range check.
- The rule spans two objects under different locks. A type cannot hold it. Write an invariant check, and a model for the checker ([14](14-verification.md)).
- The type would need more than one phantom parameter, or would be named in a hot interface between modules. Use an enum and a `switch`.
- Userland or hardware fixes the layout. A C header owns it.

## Dispatch without existentials

The kernel cannot use `any Protocol`. Three forms replace it:

| Form | Use for | Example |
|---|---|---|
| A closed `enum` and a `switch` | A set that is known when the kernel is built | The interrupt controller on each ISA |
| A generic over a protocol | Code specialised once or twice, with no stored value | Page tables over a per-ISA layout |
| A method table: a struct of functions, made from a type that conforms to a protocol, plus a context word | An open set, and anything a module registers | Filesystems, device drivers, protocols, GEOM classes |

The third is how FreeBSD already works, and it is what a loadable module needs. A missing entry does not compile. The functions are Swift's own, so they throw typed errors and take `Span`s. `@convention(c)` is for tables that C fills or calls ([`foundation`](../lld/foundation.md)).

## Errors

- Functions that can fail are `throws(Errno)`, or `throws` a small enum of their own. Never untyped `throws`, which boxes the error.
- There is no implicit conversion between error types. Each crossing is one explicit adapter: `do throws(E) { … } catch { throw error.errno }`.
- A typed-throws closure is never passed to a `rethrows` function of the standard library: 6.4 miscompiles the caught error, 6.4.4 included: a wrong value, or for some error types a compiler crash at `-Onone`. Nothing warns, so a build check refuses the pattern. It looks for a boxed error in the SIL of every kernel module, so it also refuses an untyped `throw`, which the compiler lets through. Our own helpers take `throws(E)` generically, which works.
- Running out of memory is an error value, never a trap. Every allocation in the kernel returns an optional or throws.
- A trap is for a broken invariant of ours. Plain `UInt32(x)` traps on overflow, so a value from outside is range-checked first, or converted with `truncatingIfNeeded:` or `exactly:`.

## Ownership

- Shared kernel objects (a vnode, a process, a credential) carry an intrusive atomic count. A `~Copyable` reference type holds one count and gives it back in its `deinit`, so a forgotten release does not compile and a double release cannot be written.
- Owned collections are `UniqueArray` and `UniqueBox`. Fixed ones are `InlineArray`. Views are `Span` and `MutableSpan`.
- Stored callbacks are a `@convention(c)` function and a context word, never a capturing closure. Where one has an `inout` parameter, which C has not, it is `@convention(thin)` and captures nothing. An ordinary stored function is counted at each call.
- **Lifetimes end at the last use, not at the end of the scope.** Anything that must outlive a wait, a DMA transfer or a thread that borrows it gets an explicit use afterwards (`_ = consume x`), or is used inside a closure-scoped call. Closure scope is the default for locks, pinned CPUs and powered handles.
- A failed `guard` can end a lifetime before its `else` branch runs. Join threads before judging them.
- A method on a large global is `mutating`. A non-mutating one can copy the whole value.

## Unsafe

- `-strict-memory-safety` is an error everywhere. Every unsafe use is marked `unsafe`.
- A pointer is wrapped in a `@safe` type whose **initialiser is `@unsafe`** and documents the contract. The obligation sits where the pointer is made, not where it is used.
- A file, `unsafe.tsv`, gives each source file a ceiling on its `unsafe` lines. A check fails when a count is above **or below** its row, so the file is always current. L2, L4, L5 and L6 have none, with one module as the exception: `ABI`, which turns raw memory into FreeBSD's structures so that the rest of L6 need not.
- Each `unsafe` expression has a `Sound:` comment above it, in the same declaration, that says why it is right. The same check looks for it.

## Hardware access

- **MMIO uses one mechanism:** `static inline` C accessors in one header, with volatile casts. They inline into Swift, given the flags above. SE-0556's `Volatile` replaces the header when it ships. Drivers never see either: they use typed register blocks ([08](08-drivers.md)).
- **An instruction sequence** is a compiler builtin where one exists, and otherwise a `static inline` C function with `__asm__` in a per-ISA header. That also inlines. A `.S` file is for code that must be its own symbol: vectors, entry, context switch, user copy.
- **No floating point in the kernel.** On x86-64 a `Double` would compile silently to x87.
- **Atomics count with one instruction:** `wrappingAdd`, `wrappingSubtract` and `exchange` on a word. The checked `add` compiles to a retry loop, which has starved harts on RISC-V. Every ordering weaker than sequentially consistent has a comment.

## The C boundary

| Job | Owner |
|---|---|
| Layouts fixed by FreeBSD's ABI: `struct stat`, `kinfo_proc`, `ifreq`, the loader's metadata | **FreeBSD's own headers, imported unchanged**, with C `static_assert`s on size and offsets. This is the main reason a C header owns layouts here: the contract is already written in C |
| Constants Swift must see | Typed C23 enums for our own. FreeBSD's plain macros import. Those with a cast, such as `ioctl` numbers, do not, and `./kb abi` writes them out as Swift ([`abi-import`](../lld/abi-import.md)) |
| Layouts shared with assembly | A C header with `#define`d offsets, checked by `static_assert` |
| Data that assembly reads | A C global, written from Swift |
| Large zeroed tables and stacks | Assembly `.bss`. A large Swift global is initialised lazily at `-Onone` |
| C calls Swift | Declared in a header, implemented with `@c @implementation`, keeping the C name |

**Swift does not clear the padding of a C structure it makes.** Whatever was in that memory stays, at `-Osize`. So a structure leaves the kernel only as a `Record`, built in place in zeroed memory. No function that copies out accepts a structure.

Every `.c`, `.h` and `.S` file of ours opens with why it is not Swift. "It was easier" is not a reason. The list of such files is re-audited at each toolchain release.

## Locks

Swift 6.4 has no public form of interior mutability. The obvious substitute, a plain stored value changed through a cast pointer, compiles without a warning and **loses the write** at `-Osize`. So:

- A lock is `~Copyable`, owns its value, and is used through `withLock { }`. The value is reachable only inside the closure.
- The value is in raw storage (`@_rawLayout`), which only `foundation/Cell.swift` may use. Swift's own `Atomic` is built the same way.
- **A global that holds more than constants is a `Late`**, started at a known point of the boot. Swift would make it at its first use, and an interrupt during that use could wait for ever. A build check refuses such globals.
- Each lock has a rank. A debug build checks the order at run time, as WITNESS does. The order is written once, in [05](05-execution.md).
- A lock that may be held while sleeping and one that may not are different types. Taking the first needs `inout Sleepable`.

## Build checks

Each rule above is enforced by the compiler, or by one of these. A rule and its check land in the same change. All of them exist, and each is also run on code that it must refuse.

| Check | Enforces | Where |
|---|---|---|
| No error is boxed in any kernel module | The error rules | `cmake/CheckBoxedErrors.cmake` |
| The optimised code of each module has no reference counting, no `String` or `Array`, no `any Protocol`, no floating point, and no global made at its first use | The kernel tier, and `Late` | `cmake/CheckForbiddenCode.cmake` |
| The linked kernel has none of Swift's runtime | The same, for what the standard library does inside | `cmake/CheckLinked.cmake` |
| A module imports only its own layer and those below, and only what its `CMakeLists.txt` names | The layer rules of the [architecture](../architecture.md) | `cmake/KaneModule.cmake`, and the source checks |
| `unsafe.tsv` has the exact number of `unsafe` lines of each file, L2, L4, L5 and L6 have none, and each use has a `Sound:` comment | Unsafe ceilings | Source checks |
| No `OptionSet`, and no checked atomic `add` or `subtract` | Flags and atomics rules | Source checks |
| No `nonmutating mutate` accessor: Swift 6.4.4 destroys the whole value when a part of it is changed through one, at every optimisation level (probe `NonmutatingMutateDestroys`). A `mutate` that is mutating, and `borrow`, are right | Values are ended once | Source checks |
| Every C and assembly file opens with why it is not Swift, and code in them is in L1 or `ckpi` | The C boundary | Source checks |
| Every Swift file belongs to a module | That none of these is skipped | Source checks |
| `--orphan-handling=error` at link | Every section is placed on purpose | `image/CMakeLists.txt` |
| `static_assert`s on every imported size and offset, computed for FreeBSD's own target | FreeBSD's layouts | `contract/abi/generated` |
| `./kb abi --check`, in `./kb test` | Imported headers are unchanged, and generated files are current | `tools/Sources/kb/ABI.swift` |
| The compile probes (`tests/probes`, run by `./kb probe`) | What this document says about the compiler is still true | `tests/probes` |

The source checks are in `tools/Sources/KBCore/SourceChecks.swift`. `./kb build` makes them before it compiles anything. `cmake --build` alone does not.

## Text

There is no `String` in the kernel. A line of text is made by interpolation, `log("nvme\(unit): timeout at \(hex: address)")`, in a fixed buffer on the stack. A type of ours adds itself with an extension. Names from userland are byte spans, compared as bytes.

## Testing shape

Logic that deserves host tests lives in a **lib** module that is generic over a small "world" protocol: the kernel supplies one conformance, host tests another, and the model checker a third. The generic is specialised away, so the kernel pays nothing ([14](14-verification.md)).

## Open questions

- Which of the reported compiler faults (the short-`String` corruption on ARM64, early lifetime ends) can be reproduced? The guide could not reproduce the second in simple shapes. We keep the defences either way.
- When 6.5 lifts the reference-counting limit, do services in L5 adopt classes, or does the kernel stay ownership-only for good? Decide with measurements, not before.
